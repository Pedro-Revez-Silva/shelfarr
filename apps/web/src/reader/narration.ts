import type { AccountGuard } from "../api/account-guard";
import type { Locator, ProgressPlace, ReadAlongSummary, StoredProgress } from "../contract";
import type { EpubSession, NarrationHooks } from "./epub";
import { NARRATED_CLASS } from "./epub";
import { ReaderFailure, refusalCode, refusalMessage, sessionEnded } from "./media";
import type { ProgressPort } from "./progress";
import { ListeningCheckpoints, readAlong, type CueDetail, type ListeningPlace, type NarrationPlace, type PreparedManifest, type SessionState } from "./shared";

export const FOLLOW_PREFERENCE = "shelfarr.reader.readAlongFollow.v1";
export const NARRATION_RATES = [0.75, 1, 1.25, 1.5, 1.75, 2] as const;
const SKIP_BACK = 15;
const SKIP_FORWARD = 30;

export type NarrationState = {
  state: SessionState;
  follow: boolean;
  suspended: boolean;
  started: boolean;
  rate: number;
  offer: boolean;
  problem: string | null;
  pairedConflict: boolean;
};

export type PairedAudiobook = { id: string; title: string; progress: StoredProgress | null; session: ProgressPort };

export type NarrationOptions = {
  prepared: PreparedManifest;
  audio: HTMLAudioElement;
  text: EpubSession;
  assetId: string;
  record: (place: ProgressPlace, at: number) => string | null | void;
  flush: (options?: { keepalive?: boolean }) => void;
  paired: PairedAudiobook | null;
  storage?: Pick<Storage, "getItem" | "setItem"> | null;
  now?: () => number;
};

type ManifestFetch = (input: string, init: RequestInit) => Promise<Response>;
type Current = () => boolean;
type ChosenPlace = { locator: Locator | null; observedAt: string | null; heard: NarrationPlace | null; show: ((current: Current) => Promise<void>) | null };

export class NarrationUnavailable extends Error {}

export function narratedSummary(summary: ReadAlongSummary | undefined): (ReadAlongSummary & { manifest_url: string; generation: string }) | null {
  if (summary?.status !== "available" || !summary.manifest_url || !summary.generation) return null;
  if (summary.text_bytes === undefined || summary.text_bytes > readAlong.WEB_TEXT_LIMIT) return null;
  return { ...summary, manifest_url: summary.manifest_url, generation: summary.generation };
}

export function narrationNote(summary: ReadAlongSummary | undefined): string | null {
  switch (summary?.status) {
    case "available":
      return summary.text_bytes !== undefined && summary.text_bytes <= readAlong.WEB_TEXT_LIMIT
        ? null
        : "This book's narration is aligned, but its text and images exceed the web reader's 32 MiB limit. Use a native Shelfarr app to read along.";
    case "stale":
    case "invalid":
      return `${summary.reason ?? "This book's narration data can't be used."} Reading works as usual.`;
    case "unaligned":
      return summary.audiobook ? `“${summary.audiobook.title}” isn't aligned with this text, so read-along isn't available. You can listen to it on its own.` : null;
    default:
      return null;
  }
}

export function describeNarration(prepared: PreparedManifest, paired: { title: string } | null | undefined): string {
  const source = prepared.source === "imported" ? `Narrated by “${paired?.title ?? "the audiobook"}”, aligned to this edition.` : "Narration from this book.";
  return [source, readAlong.describeCoverage(prepared.coverage)].filter(Boolean).join(" ");
}

export async function loadManifest(
  summary: { manifest_url: string; generation: string },
  assetId: string,
  guard: AccountGuard,
  signal: AbortSignal,
  fetcher: ManifestFetch = fetch,
): Promise<PreparedManifest> {
  const url = new URL(summary.manifest_url, window.location.href);
  if (url.origin !== window.location.origin) throw new NarrationUnavailable("This book's read-along data must come from this server.");
  guard.assertActive();
  const askedAt = Date.now();
  let response: Response;
  try {
    response = await fetcher(`${url.pathname}${url.search}`, { credentials: "same-origin", cache: "no-store", redirect: "error", referrerPolicy: "no-referrer", signal, headers: { Accept: "application/json" } });
  } catch (error) {
    if (error instanceof DOMException && error.name === "AbortError") throw error;
    throw new NarrationUnavailable("This book's narration couldn't be loaded. Check your connection, then reload the page.");
  }
  if (!response.ok) {
    const code = await refusalCode(response, guard, askedAt);
    if (sessionEnded(code)) throw new ReaderFailure(refusalMessage(code) ?? "Your session ended, so the book was not opened.");
    throw new NarrationUnavailable("This book's read-along data is unavailable. Reload the page or sign in again.");
  }
  try {
    return readAlong.prepareManifest(await response.json(), { assetId, generation: summary.generation });
  } catch (error) {
    throw new NarrationUnavailable(error instanceof Error ? error.message : "This book's read-along data can't be used.");
  }
}

function trackOf(key: string): number {
  return Number(String(key).split(":")[1]);
}

export class NarrationSession implements NarrationHooks {
  private readonly options: NarrationOptions;
  private readonly prepared: PreparedManifest;
  private readonly session: InstanceType<typeof readAlong.ReadAlongSession>;
  private readonly listeners = new Set<() => void>();
  private readonly now: () => number;
  private snapshot: NarrationState;
  private readSinceHeard = false;
  private finished = false;
  private resuming = false;
  private closed = false;
  private epoch = 0;
  private placing: Promise<boolean> = Promise.resolve(true);
  private retry: ChosenPlace | null = null;
  private offered: NarrationPlace | null = null;
  private highlighted: Element | null = null;
  private highlightedCue: number | null = null;
  private heardPlace: { cue: number; cfi: string } | null = null;
  private readonly unsubscribePaired: (() => void) | null;

  constructor(options: NarrationOptions) {
    this.options = options;
    this.prepared = options.prepared;
    this.now = options.now ?? (() => Date.now());
    this.snapshot = { state: "paused", follow: this.storedFollow(), suspended: false, started: false, rate: 1, offer: false, problem: null, pairedConflict: false };
    const checkpoints = new ListeningCheckpoints({ record: (place) => this.heard(place) });
    options.audio.defaultPlaybackRate = 1;
    options.audio.playbackRate = 1;
    this.session = new readAlong.ReadAlongSession({
      prepared: this.prepared,
      audio: options.audio,
      checkpoints,
      resolveUrl: (url) => this.sameOrigin(url),
      onCue: (cue, detail) => this.cue(cue, detail),
      onState: (state) => this.changed(state),
      onError: (message) => this.update({ problem: message }),
      onRecord: () => this.flush(),
    });
    const paired = options.paired?.session;
    this.unsubscribePaired = paired ? paired.subscribe(() => this.update({ pairedConflict: paired.getState().kind === "conflict" })) : null;
    this.mediaSession(true);
  }

  getState = (): NarrationState => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  playing(): boolean {
    return this.session.playing;
  }

  heardAnchor(): string | null {
    if (!this.snapshot.follow || this.snapshot.suspended || !this.session.playing) return null;
    const cue = this.session.cue;
    return cue >= 0 && this.heardPlace?.cue === cue ? this.heardPlace.cfi : null;
  }

  browsing(): void {
    if (this.snapshot.follow) this.update({ suspended: true });
  }

  readOn(): void {
    this.epoch += 1;
    this.retry = null;
    this.readSinceHeard = true;
  }

  shown(): void {
    if (this.highlightedCue !== null) this.highlight(this.highlightedCue);
  }

  place(locator: Locator | null, observedAt: string | null, show: ((current: Current) => Promise<void>) | null = null): Promise<boolean> {
    return this.choose({ locator, observedAt, heard: null, show });
  }

  private choose(chosen: ChosenPlace): Promise<boolean> {
    if (chosen.show) this.session.hold();
    this.epoch += 1;
    this.retry = null;
    const epoch = this.epoch;
    const run = this.settlePlace(chosen, () => !this.closed && this.epoch === epoch);
    this.placing = run;
    return run;
  }

  private async settlePlace(chosen: ChosenPlace, current: Current): Promise<boolean> {
    let placed = false;
    try {
      await chosen.show?.(current);
      placed = current() && (await this.narrate(chosen, current)) && current();
    } catch {
      placed = false;
    }
    if (!placed && current()) this.retry = chosen;
    return placed;
  }

  private async narrate(chosen: ChosenPlace, current: Current): Promise<boolean> {
    const { locator, observedAt, heard: chosenHeard } = chosen;
    if (chosenHeard) {
      if ((await this.session.prepare(chosenHeard.track, chosenHeard.ms)) === false || !current()) return false;
      this.readSinceHeard = false;
      this.update({ suspended: false });
      return true;
    }
    const place = locator ? readAlong.placeFromLocator(this.prepared, locator) : null;
    const paired = this.options.paired;
    const audiobook = paired?.progress;
    const heard = audiobook?.position_seconds != null ? readAlong.placeFromAudio(this.prepared, audiobook.asset_id, audiobook.position_seconds) : null;
    const ebookTime = Date.parse(observedAt ?? "");
    const audioTime = Date.parse(audiobook?.observed_at ?? "");
    const later = Number.isFinite(audioTime) && (!Number.isFinite(ebookTime) || audioTime > ebookTime);
    if (heard && (!place || later) && heard.cue !== place?.cue) {
      this.offered = heard;
      this.update({ offer: true });
    }
    if (!place) {
      if (locator) this.readSinceHeard = true;
      return true;
    }
    if ((await this.session.prepare(place.track, place.ms)) === false || !current()) return false;
    this.readSinceHeard = !locator?.locations?.["readAlong"];
    return true;
  }

  async useOffer(): Promise<void> {
    const place = this.offered;
    this.offered = null;
    this.update({ offer: false });
    if (!place || this.closed) return;
    this.options.text.forgetMoves();
    await this.choose({ locator: null, observedAt: null, heard: place, show: (current) => this.options.text.follow(readAlong.hrefOf(this.prepared, place.cue), this.prepared.fragments[place.cue] ?? "", current) });
  }

  dismissOffer(): void {
    this.offered = null;
    this.update({ offer: false });
  }

  async toggle(forcePlay = false): Promise<void> {
    if (this.closed) return;
    const session = this.session;
    if (session.playing && !forcePlay) return session.pause();
    if (session.playing || this.resuming) return;
    this.resuming = true;
    this.update({ problem: null });
    try {
      const epoch = this.epoch;
      await this.placing;
      if (this.closed || epoch !== this.epoch) return;
      const retry = this.retry;
      if (retry) {
        if (!(await this.choose(retry))) {
          if (this.retry) this.update({ problem: "The chosen place couldn't be opened, so narration stays paused. Try Play again." });
          return;
        }
      }
      if (this.readSinceHeard || session.track < 0 || this.finished) {
        this.finished = false;
        const cue = this.options.text.firstCueInView(this.prepared);
        this.readSinceHeard = false;
        this.update({ suspended: false });
        await session.playFrom(cue >= 0 ? cue : 0);
        return;
      }
      this.update({ suspended: false });
      await session.resume();
    } finally {
      this.resuming = false;
    }
  }

  pause(): void {
    this.session.pause();
  }

  holdForPlace(): void {
    this.epoch += 1;
    this.session.hold();
  }

  back(): void {
    this.session.skip(-SKIP_BACK);
  }

  forward(): void {
    this.session.skip(SKIP_FORWARD);
  }

  setRate(rate: number): void {
    this.options.audio.defaultPlaybackRate = rate;
    this.options.audio.playbackRate = rate;
    this.update({ rate });
  }

  setFollow(follow: boolean): boolean {
    const resume = follow && this.session.playing;
    this.update({ follow, suspended: resume ? false : this.snapshot.suspended });
    if (resume) void this.followCue(this.session.cue, true);
    return this.rememberFollow(follow);
  }

  returnToNarration(): void {
    this.update({ suspended: false });
    const session = this.session;
    const cue = session.cue >= 0 ? session.cue : readAlong.cueReached(this.prepared, session.track, session.positionMs);
    void this.followCue(cue, true);
  }

  settle(): void {
    this.session.settle();
    this.flush();
  }

  leave(): void {
    this.session.settle();
    this.options.paired?.session.flush({ keepalive: true });
  }

  depart(waitMs: number): Promise<void> {
    this.session.settle();
    this.holdForPlace();
    this.options.flush();
    return this.options.paired?.session.drain(waitMs) ?? Promise.resolve();
  }

  close(): void {
    if (this.closed) return;
    this.session.settle();
    this.closed = true;
    this.session.close();
    this.options.flush({ keepalive: true });
    this.options.paired?.session.flush({ keepalive: true });
    this.unsubscribePaired?.();
    this.highlighted?.classList.remove(NARRATED_CLASS);
    this.highlighted = null;
    this.mediaSession(false);
    this.listeners.clear();
  }

  private rememberFollow(follow: boolean): boolean {
    try {
      this.options.storage?.setItem(FOLLOW_PREFERENCE, follow ? "on" : "off");
      return true;
    } catch {
      return false;
    }
  }

  private storedFollow(): boolean {
    try {
      return this.options.storage?.getItem(FOLLOW_PREFERENCE) !== "off";
    } catch {
      return true;
    }
  }

  private sameOrigin(address: string): string {
    const url = new URL(address, window.location.href);
    if (url.origin !== window.location.origin) throw new NarrationUnavailable("The narration must come from this server.");
    return url.href;
  }

  private flush(): void {
    this.options.flush();
    this.options.paired?.session.flush();
  }

  private heard({ asset_id: key, position_seconds: seconds }: ListeningPlace): void {
    if (this.closed) return;
    const track = trackOf(key);
    const ms = Math.round(seconds * 1000);
    const prepared = this.prepared;
    const cue = readAlong.cueReached(prepared, track, ms);
    const at = this.now();
    let observedAt: string | undefined;
    if (cue >= 0) {
      const href = readAlong.hrefOf(prepared, cue);
      const element = this.options.text.elementFor(href, prepared.fragments[cue] ?? "");
      const locator = readAlong.locatorFor(prepared, track, ms, { cfi: element ? this.options.text.elementCfi(href, element) : undefined, totalProgression: this.options.text.totalProgression(href) });
      if (locator) observedAt = this.options.record({ asset_id: this.options.assetId, locator }, at) ?? undefined;
      this.readSinceHeard = false;
    }
    const audioAsset = prepared.audio[track]?.asset_id;
    if (this.options.paired && audioAsset) this.options.paired.session.record({ asset_id: audioAsset, position_seconds: Math.max(0, seconds) }, at, observedAt);
  }

  private changed(state: SessionState): void {
    if (this.closed) return;
    const playing = state === "playing";
    if (playing) this.dismissOffer();
    if (state === "finished") this.finished = true;
    this.update({ state, started: this.snapshot.started || playing });
  }

  private cue(cue: number, { reached }: CueDetail): void {
    if (this.closed) return;
    const playing = this.session.playing;
    this.highlight(cue >= 0 ? cue : playing ? -1 : reached);
    if (cue >= 0 && playing && this.snapshot.follow && !this.snapshot.suspended) void this.followCue(cue, false);
  }

  private highlight(cue: number): void {
    this.highlighted?.classList.remove(NARRATED_CLASS);
    this.highlighted = null;
    this.highlightedCue = cue;
    if (cue < 0) return;
    const href = readAlong.hrefOf(this.prepared, cue);
    const element = this.options.text.elementFor(href, this.prepared.fragments[cue] ?? "");
    if (!element) return;
    element.classList.add(NARRATED_CLASS);
    this.highlighted = element;
    if (this.heardPlace?.cue === cue) return;
    const cfi = this.options.text.elementCfi(href, element);
    if (cfi) this.heardPlace = { cue, cfi };
  }

  private followCue(cue: number, force: boolean): Promise<void> {
    if (cue < 0) return Promise.resolve();
    const epoch = this.epoch;
    const still = () => !this.closed && this.epoch === epoch && (force || (!this.snapshot.suspended && this.snapshot.follow && this.session.cue === cue));
    return this.options.text.follow(readAlong.hrefOf(this.prepared, cue), this.prepared.fragments[cue] ?? "", still).then(() => {
      if (!this.closed && this.highlightedCue !== null) this.highlight(this.highlightedCue);
    });
  }

  private mediaSession(on: boolean): void {
    if (!("mediaSession" in navigator)) return;
    const handlers: [MediaSessionAction, (() => void) | null][] = [
      ["play", on ? () => void this.toggle(true) : null],
      ["pause", on ? () => this.pause() : null],
      ["seekbackward", on ? () => this.back() : null],
      ["seekforward", on ? () => this.forward() : null],
    ];
    for (const [action, handler] of handlers) {
      try {
        navigator.mediaSession.setActionHandler(action, handler);
      } catch {
        continue;
      }
    }
  }

  private update(change: Partial<NarrationState>): void {
    this.snapshot = { ...this.snapshot, ...change };
    for (const listener of [...this.listeners]) listener();
  }
}
