declare module "*/app/javascript/consumer_epub_places.js" {
  export type EpubPoint = { cfi: string; href: string; index: number; displayed: { page: number; total: number } };
  export type EpubLocation = { start: EpubPoint; end?: EpubPoint; atStart?: boolean; atEnd?: boolean };

  export interface EpubContents {
    document: Document;
    window: Window;
    sectionIndex: number;
    cfiFromNode(node: Node): string;
    cfiFromRange(range: Range): string;
  }

  export interface EpubView {
    expand?: () => void;
    contents?: { document?: Document };
  }

  export interface EpubRendition {
    display(target?: string): Promise<unknown>;
    next(): Promise<unknown>;
    prev(): Promise<unknown>;
    on(event: "relocated", listener: (location: EpubLocation) => void): void;
    on(event: "resized", listener: () => void): void;
    on(event: "displayerror", listener: (reason: unknown) => void): void;
    hooks: { content: { register(hook: (contents: EpubContents) => void): void } };
    themes: { default(rules: Record<string, Record<string, string>>): void; fontSize(size: string): void; override(name: string, value: string, priority?: boolean): void; removeOverride(name: string): void };
    getContents(): EpubContents[];
    currentLocation(): EpubLocation | undefined;
    location?: EpubLocation;
    getRange(cfi: string): Range;
    views(): { all?: () => EpubView[] };
    reportLocation(): Promise<unknown>;
  }

  export type EpubNavItem = { href: string; label: string; subitems?: EpubNavItem[] };

  export interface EpubSection {
    href: string;
    index: number;
    output?: string;
    render(...args: unknown[]): Promise<string>;
  }

  export type EpubPackaging = { manifest?: Record<string, { type?: string; href?: string }> };

  export interface EpubBook {
    open(input: ArrayBuffer): Promise<unknown>;
    open(input: string, what: "directory"): Promise<unknown>;
    unpack(packaging: EpubPackaging): unknown;
    spine: { length: number; spineItems: EpubSection[]; get(target: number | string): EpubSection | null };
    loaded: { navigation: Promise<{ toc: EpubNavItem[] }> };
    resolve(href: string): string;
    path: { relative(path: string): string };
    renderTo(element: Element, options: { width: string; height: string; spread: "none"; allowScriptedContent: false; allowPopups: false }): EpubRendition;
    destroy(): void;
    resources?: { replacementUrls?: unknown[] };
  }

  export interface Purifier {
    addHook(entry: "uponSanitizeAttribute", hook: (node: Element, data: { attrName: string; attrValue: string; forceKeepAttr?: boolean }) => void): void;
    removeHook(entry: "uponSanitizeAttribute", hook?: unknown): unknown;
    sanitize(html: string, options: Record<string, unknown>): string;
  }

  export type FragmentLocator = { locations?: { cfi?: unknown; progression?: number | null; fragments?: unknown } | null } | null | undefined;

  export function ownBookImages(book: EpubBook, origin: string): Set<string>;
  export function sanitizeSection(purifier: Purifier, html: string, options: { images: Set<string>; base: string }): string;
  export function linkHref(node: Element | null | undefined): string | null;
  export function bookLinks(root: ParentNode): HTMLElement[];
  export function linkAround(target: EventTarget | null): HTMLElement | null;
  export function revokeBookBlobs(book: EpubBook | null | undefined): void;
  export function sectionBase(book: EpubBook, href: string, origin: string): string;
  export function fragmentOf(locator: FragmentLocator): string | null;
  export function restorableFraction(locator: FragmentLocator): number | null;
  export function fractionPlace(contents: EpubContents, progression: number): string | null;
  export function elementCfi(contents: EpubContents, element: Element): string;
  export function settleFrames(rendition: EpubRendition): Promise<void>;
  export function pageCfi(rendition: EpubRendition, viewport: Element, location: EpubLocation | undefined): string | undefined;
  export function textOnPage(range: Range | null, onPage: (rect: DOMRect) => boolean): boolean;
  export function pageProgression(start: EpubPoint, spineLength: number): { fraction: number; total: number };
  export function insideStreamBase(book: EpubBook | null | undefined, href: string | undefined, base: URL): boolean;
  export function streamedResourceRequest(base: URL, options?: { signal?: AbortSignal; fetch?: typeof fetch }): (target: string, type?: string) => Promise<unknown>;
}

declare module "*/app/javascript/consumer_progress_sync.js" {
  export type ListeningPlace = { asset_id: string; position_seconds: number };

  export class ListeningCheckpoints {
    static INTERVAL: number;
    static REWIND: number;
    active: boolean;
    floor: number | null;
    skipRewind: boolean;
    constructor(options: { record: (place: ListeningPlace) => void; now?: () => number });
    restored(position: number, assetId: string): void;
    resume(position: number): number;
    deliberate(position: number, assetId: string, paused: boolean): void;
    continued(assetId: string, position?: number): void;
    tick(position: number, assetId: string): boolean;
    settle(position: number, assetId: string): boolean;
  }

  export function plausibleObservedAt(value: unknown, now: number): number | null;
  export function samePlace(left: unknown, right: unknown): boolean;

  export type SyncStatus = "local" | "storage" | "syncing" | "saved" | "offline" | "signin" | "reload" | "rejected" | "conflict";

  export type SyncedPlace = { asset_id: string; locator?: unknown; position_seconds?: number | null };

  export type RestoredPlace<Progress> = { source: "server"; progress: Progress } | { source: "local"; progress: SyncedPlace; observedAt: string };

  export type ProgressSyncOptions<Progress> = {
    url: string;
    account: string;
    base?: string;
    publication: string;
    version?: number;
    assets?: string[];
    storage?: Storage | null;
    now?: () => number;
    onStatus?: (kind: SyncStatus, detail: string | null) => void;
    onConflict?: (remote: Progress | null) => void;
    onRemote?: (remote: Progress) => void;
    onServerProgress?: (progress: Progress) => void;
    syncDelay?: number;
    retryDelays?: number[];
  };

  export default class ConsumerProgressSync<Progress = unknown> {
    constructor(options: ProgressSyncOptions<Progress>);
    serverVersion: number;
    readonly durable: boolean;
    readonly blocked: boolean;
    readonly conflict: { remote: Progress | null } | null;
    readonly waiting: boolean;
    restorePlace(server: Progress | null): RestoredPlace<Progress> | null;
    record(place: SyncedPlace, observedAt?: string): boolean;
    flush(): Promise<void>;
    retry(): Promise<void>;
    keepLocal(): Promise<void>;
    useRemote(): Progress | null;
    close(): Promise<void>;
  }
}

declare module "*/app/javascript/consumer_offline.js" {
  export const DB_NAME: string;
  export const ACCOUNT_LIMIT_BYTES: number;
  export const MESSAGES: Record<string, string>;

  export class OfflineError extends Error {
    kind: string;
  }

  export type OfflineAsset = {
    id: string;
    filename: string;
    format: string;
    media_type: string;
    size_bytes: number;
    position: number;
    content_url: string;
    page_count?: number;
    reading_order_url?: string;
    read_along?: Record<string, unknown>;
  };

  export type OfflinePublication = {
    id: string;
    title: string;
    author: string;
    description: string;
    book_type: string;
    content_kind: string | null;
    cover_style: string;
    reading_status: string | null;
    progress: unknown;
    progress_url: string;
    progress_scope: { account: string; base: string };
    assets: OfflineAsset[];
    read_along_audiobook?: unknown;
  };

  export type DownloadRecord = {
    key: string;
    scope: string;
    deployment: string;
    account: string;
    id: string;
    publication: OfflinePublication | null;
    pending: OfflinePublication | null;
    done: string[];
    error: { kind: string; message: string } | null;
    gone?: boolean;
    latest?: OfflinePublication | null;
    createdAt?: number;
    completedAt?: number | null;
    updatedAt?: number;
  };

  export type DownloadState =
    | { kind: "none" }
    | { kind: "ready"; total: number }
    | { kind: "downloading" | "paused" | "failed"; update: boolean; total: number; done: number; files: number; filesDone: number; error: { kind: string; message: string } | null };

  export type ActiveAccount = { deployment: string; account: string; confirmedAt: number; maxAgeDays: number; expired: boolean };

  export function support(env?: unknown): { ok: true } | { ok: false; reason: "insecure" | "unsupported" };
  export function deploymentOf(base: string, origin?: string): string;
  export function scopeOf(deployment: string, account: string): string;
  export function recordKey(scope: string, id: string): string;
  export function snapshot(publication: unknown): OfflinePublication;
  export function editionOf(publication: unknown): string;
  export function bytesOf(publication: unknown): number;
  export function storedBytes(record: DownloadRecord): number;
  export function stateOf(record: DownloadRecord | null | undefined, running?: boolean): DownloadState;
  export function formatBytes(bytes: number): string;
  export function getRecord(key: string): Promise<DownloadRecord | undefined>;
  export function listRecords(scope: string): Promise<DownloadRecord[]>;
  export function confirmAccount(options: { base: string; account: string; maxAgeDays: number; current?: () => boolean }): Promise<boolean>;
  export function clearAccount(base: string, confirmedBefore?: number): Promise<boolean>;
  export function activeAccount(base: string, now?: number): Promise<ActiveAccount | null>;
  export function hasWorker(base: string): Promise<boolean>;
  export function storageState(): Promise<{ quota: number | null; usage: number | null; persisted: boolean | null }>;
  export function requestPersistence(): Promise<boolean>;
  export function persistenceNote(persisted: boolean): string;
  export function verify(record: DownloadRecord): Promise<boolean>;
  export function markEvicted(record: DownloadRecord): Promise<DownloadRecord | null>;
  export function subscribe(deployment: string, handler: (type: "change" | "progress", detail: { key?: string; received?: number } | undefined) => void): () => void;
  export function isRunning(key: string): Promise<boolean>;
  export function download(publication: unknown): Promise<string>;
  export function resume(key: string): Promise<void>;
  export function cancel(key: string): Promise<void>;
  export function remove(key: string): Promise<void>;
  export function removeAll(scope: string): Promise<void>;
  export function otherAccounts(deployment: string, account: string): Promise<{ count: number; bytes: number; scopes: string[] }>;
  export function removeOtherAccounts(deployment: string, account: string): Promise<void>;
  export function rememberProgress(key: string, progress: unknown, readingStatus?: string | null): Promise<void>;
  export function refresh(records: DownloadRecord[], url: string, account: string): Promise<(DownloadRecord | undefined)[]>;
}

declare module "*/app/javascript/consumer_page_reader.js" {
  export type PageFormat = "pdf" | "cbz";
  export type PageResources = { worker: string; files: Record<string, Record<string, string>> };
  export type PageAsset = { id: string; size_bytes: number; page_count?: number | undefined };
  export type ComicItem = { position: number; href: string; media_type: string };
  export type PageLocator = { href: string; type: string; locations: { position: number; totalProgression: number; fragments?: string[] } };
  export type RestoredPage = { position: number; exact: boolean };
  export type PageZone = "previous" | "next" | "middle";
  export type PageChange = { activity: boolean; shown: boolean };

  export class PageError extends Error {
    constructor(message: string, kind?: string);
    kind: string;
  }

  export class PageReader {
    constructor(options: {
      element: HTMLElement;
      asset: PageAsset;
      format: PageFormat;
      resources: PageResources | null;
      orderURL: string | null;
      label?: string;
      onChange: (position: number, count: number, change: PageChange) => void;
      onTap: (zone: PageZone) => void;
      onError: (message: string) => void;
      fetch?: (input: string, init: RequestInit) => Promise<Response>;
      loadEngine?: () => Promise<unknown>;
    });
    readonly count: number;
    readonly zoomed: boolean;
    zoom: number;
    position: number;
    displayedPosition: number;
    stage?: HTMLElement;
    page?: HTMLElement;
    open(url: string): Promise<number>;
    items(): ComicItem[];
    locator(position: number): PageLocator;
    show(position: number, options?: { activity?: boolean }): Promise<void>;
    next(): Promise<void> | undefined;
    previous(): Promise<void> | undefined;
    go(position: number): Promise<void>;
    zoomIn(): Promise<void>;
    zoomOut(): Promise<void>;
    fit(): Promise<void>;
    destroy(): void;
  }

  export function restoredPage(format: PageFormat, locator: unknown, count: number, items?: ComicItem[]): RestoredPage;
}

declare module "*/app/javascript/consumer_read_along.js" {
  import type { ListeningCheckpoints } from "*/app/javascript/consumer_progress_sync.js";

  export type ReadAlongTrack = { url: string; asset_id?: string; kind?: string };
  export type ReadAlongCoverage = { complete?: boolean; text_sections?: number; aligned_sections?: number };
  export type PreparedManifest = {
    generation: string;
    source: string;
    assetId: string;
    texts: string[];
    audio: ReadAlongTrack[];
    coverage: ReadAlongCoverage;
    resourcesUrl: string;
    resourcesBytes: number;
    count: number;
    begins: Float64Array;
    ends: Float64Array;
    audioOf: Int32Array;
    textOf: Int32Array;
    fragments: string[];
    byAudio: number[][];
  };
  export type NarrationPlace = { track: number; ms: number; cue: number; exact: boolean };
  export type ReadAlongLocator = { href: string; type: string; locations: Record<string, unknown> };
  export type SessionState = "playing" | "paused" | "finished";
  export type CueDetail = { track: number; ms: number; reached: number };

  export const WEB_TEXT_LIMIT: number;

  export class ReadAlongError extends Error {
    kind: "invalid" | "changed";
  }

  export function prepareManifest(manifest: unknown, options: { assetId: string; generation: string; origin?: string }): PreparedManifest;
  export function hrefOf(prepared: PreparedManifest, cue: number): string;
  export function cueReached(prepared: PreparedManifest, track: number, ms: number): number;
  export function locatorFor(prepared: PreparedManifest, track: number, ms: number, extra?: Record<string, unknown>): ReadAlongLocator | null;
  export function placeFromLocator(prepared: PreparedManifest, locator: unknown): NarrationPlace | null;
  export function placeFromAudio(prepared: PreparedManifest, assetId: string, seconds: number): NarrationPlace | null;
  export function describeCoverage(coverage: ReadAlongCoverage): string;

  export class ReadAlongSession {
    constructor(options: {
      prepared: PreparedManifest;
      audio: HTMLAudioElement;
      checkpoints: ListeningCheckpoints;
      onCue?: (cue: number, detail: CueDetail) => void;
      onState?: (state: SessionState) => void;
      onError?: (message: string) => void;
      onRecord?: (reason: string) => void;
      resolveUrl?: (url: string) => string;
    });
    readonly playing: boolean;
    readonly positionMs: number;
    track: number;
    cue: number;
    prepare(track: number, ms: number): Promise<boolean>;
    resume(): Promise<unknown>;
    playFrom(cue: number): Promise<void>;
    skip(seconds: number): void;
    pause(): void;
    hold(): void;
    settle(): void;
    close(): void;
  }
}

declare module "*/app/javascript/web_app_install.js" {
  export function runningAsInstalledApp(): boolean;
  export function installOffered(): boolean;
  export function installedDuringThisVisit(): boolean;
  export function askToInstall(): Promise<"accepted" | "dismissed" | "unavailable">;
  export function subscribe(subscriber: () => void): () => boolean;
}
