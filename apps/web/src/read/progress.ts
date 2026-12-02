import type { Locator, ProgressPlace, StoredProgress } from "../contract";
import type { ProgressPort, SaveState } from "../reader/progress";
import { ConsumerProgressSync, type SyncStatus } from "./classic";

export type PlaceStatus =
  | { kind: "idle" }
  | { kind: "kept" }
  | { kind: "syncing" }
  | { kind: "saved" }
  | { kind: "offline" }
  | { kind: "signin" }
  | { kind: "reload" }
  | { kind: "storage" }
  | { kind: "rejected"; message: string | null }
  | { kind: "remote"; remote: StoredProgress }
  | { kind: "conflict"; remote: StoredProgress | null; local: ProgressPlace | null };

export type ClassicProgressOptions = {
  url: string;
  account: string;
  base: string;
  publication: string;
  saved: StoredProgress | null;
  assets: readonly string[];
  storage?: Storage | null;
  now?: () => number;
  confirmed?: (progress: StoredProgress) => void;
  onRemote?: (remote: StoredProgress) => boolean;
  syncDelay?: number;
};

export type Restored = { place: ProgressPlace; observedAt: string | null; local: boolean } | null;

function placeFrom(source: { asset_id: string; locator?: unknown; position_seconds?: number | null } | null | undefined): ProgressPlace | null {
  if (!source) return null;
  if (source.locator && typeof source.locator === "object") return { asset_id: source.asset_id, locator: source.locator as Locator };
  if (typeof source.position_seconds === "number") return { asset_id: source.asset_id, position_seconds: source.position_seconds };
  return null;
}

const LEAVE_POLL_MS = 25;

export class ClassicProgress implements ProgressPort {
  private readonly sync: ConsumerProgressSync<StoredProgress>;
  private readonly listeners = new Set<() => void>();
  private readonly now: () => number;
  private readonly confirmed: ((progress: StoredProgress) => void) | undefined;
  private readonly arrived: ((remote: StoredProgress) => boolean) | undefined;
  private status: PlaceStatus = { kind: "idle" };
  private saveState: SaveState = { kind: "idle" };
  private latest: number | null = null;
  private stopped = false;
  private stopping: ReturnType<typeof setTimeout> | null = null;
  private readonly savedVersion: number;

  constructor(options: ClassicProgressOptions) {
    this.savedVersion = options.saved?.version ?? 0;
    this.now = options.now ?? (() => Date.now());
    this.confirmed = options.confirmed;
    this.arrived = options.onRemote;
    this.sync = new ConsumerProgressSync<StoredProgress>({
      url: options.url,
      account: options.account,
      base: options.base,
      publication: options.publication,
      version: options.saved?.version ?? 0,
      assets: [...options.assets],
      ...(options.storage !== undefined ? { storage: options.storage } : {}),
      now: this.now,
      ...(options.syncDelay !== undefined ? { syncDelay: options.syncDelay } : {}),
      onStatus: (kind, detail) => this.onStatus(kind, detail),
      onConflict: (remote) => this.set({ kind: "conflict", remote, local: this.localPlace() }),
      onRemote: (remote) => this.onRemote(remote),
      onServerProgress: (progress) => this.confirmed?.(progress),
    });
    const conflict = this.sync.conflict;
    if (conflict) this.set({ kind: "conflict", remote: conflict.remote, local: this.localPlace() });
    else if (!this.sync.durable) this.set({ kind: "storage" });
  }

  restore(server: StoredProgress | null): Restored {
    const restored = this.sync.restorePlace(server);
    if (!restored) return null;
    if (restored.source === "server") {
      const place = placeFrom(restored.progress);
      return place ? { place, observedAt: restored.progress.observed_at, local: false } : null;
    }
    const place = placeFrom(restored.progress);
    return place ? { place, observedAt: restored.observedAt, local: true } : null;
  }

  get waiting(): boolean {
    return this.sync.waiting;
  }

  get durable(): boolean {
    return this.sync.durable;
  }

  getState = (): SaveState => this.saveState;

  getStatus = (): PlaceStatus => this.status;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  record(place: ProgressPlace, at: number = this.now(), observedAt?: string): string | null {
    if (this.stopped) return null;
    const stamped = this.stamp(observedAt ? Date.parse(observedAt) : at);
    if (this.status.kind === "remote") this.set({ kind: "idle" });
    this.sync.record(place.locator ? { asset_id: place.asset_id, locator: place.locator } : { asset_id: place.asset_id, position_seconds: place.position_seconds }, stamped);
    return stamped;
  }

  refreshed(latest: StoredProgress | null): void {
    if (this.stopped) return;
    const known = Math.max(this.savedVersion, this.sync.serverVersion);
    if (latest && latest.version > known && this.sync.restorePlace(latest)?.source === "server") this.onRemote(latest);
    if (this.sync.waiting) this.flush();
  }

  flush(): void {
    if (this.stopped) return;
    void this.sync.flush();
  }

  retry(): void {
    if (this.stopped) return;
    void this.sync.retry();
  }

  keepLocal(): void {
    if (this.stopped || this.status.kind !== "conflict") return;
    void this.sync.keepLocal();
  }

  useRemote(): StoredProgress | null {
    if (this.status.kind === "remote") {
      const remote = this.status.remote;
      this.set({ kind: "idle" });
      return remote;
    }
    if (this.status.kind !== "conflict") return null;
    const remote = this.sync.useRemote();
    this.set({ kind: "saved" });
    return remote;
  }

  dismissRemote(): void {
    if (this.status.kind === "remote") this.set({ kind: "idle" });
  }

  get unsaved(): boolean {
    return !this.stopped && !this.sync.durable && this.sync.waiting;
  }

  async drain(timeoutMs: number): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    await Promise.race([this.sync.flush(), new Promise((resolve) => setTimeout(resolve, timeoutMs))]);
    while (!this.stopped && this.sync.waiting && this.status.kind === "syncing" && Date.now() < deadline) {
      await new Promise((resolve) => setTimeout(resolve, LEAVE_POLL_MS));
    }
  }

  stop(): void {
    if (this.stopped || this.stopping) return;
    this.stopping = setTimeout(() => {
      this.stopping = null;
      this.stopped = true;
      void this.sync.close();
    }, 0);
  }

  resume(): void {
    if (!this.stopping) return;
    clearTimeout(this.stopping);
    this.stopping = null;
  }

  private stamp(at: number): string {
    const base = Number.isFinite(at) ? at : this.now();
    const value = this.latest !== null && this.latest >= base ? this.latest + 1 : base;
    this.latest = value;
    return new Date(value).toISOString();
  }

  private localPlace(): ProgressPlace | null {
    const restored = this.sync.restorePlace(null);
    return restored?.source === "local" ? placeFrom(restored.progress) : null;
  }

  private onRemote(remote: StoredProgress): void {
    if (this.arrived?.(remote)) return;
    this.set({ kind: "remote", remote });
  }

  private onStatus(kind: SyncStatus, detail: string | null): void {
    if (kind === "conflict") {
      const conflict = this.sync.conflict;
      this.set({ kind: "conflict", remote: conflict?.remote ?? null, local: this.localPlace() });
      return;
    }
    if (this.status.kind === "remote" && (kind === "saved" || kind === "syncing" || kind === "local")) return;
    switch (kind) {
      case "local":
        return this.set({ kind: "kept" });
      case "syncing":
        return this.set({ kind: "syncing" });
      case "rejected":
        return this.set({ kind: "rejected", message: detail });
      default:
        return this.set({ kind });
    }
  }

  private set(status: PlaceStatus): void {
    this.status = status;
    this.saveState = saveStateOf(status);
    for (const listener of [...this.listeners]) listener();
  }
}

function saveStateOf(status: PlaceStatus): SaveState {
  switch (status.kind) {
    case "idle":
      return { kind: "idle" };
    case "kept":
    case "syncing":
      return { kind: "saving" };
    case "saved":
      return { kind: "saved" };
    case "rejected":
      return { kind: "rejected", message: status.message ?? "" };
    case "remote":
      return { kind: "remote", remote: status.remote };
    case "conflict":
      return status.local ? { kind: "conflict", remote: status.remote, local: status.local } : { kind: "uncertain" };
    case "reload":
      return { kind: "token_refused" };
    default:
      return { kind: "uncertain" };
  }
}
