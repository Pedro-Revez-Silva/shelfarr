import type { Locator, ProgressPlace } from "../contract";
import type { ReaderEngine } from "./engine";
import { places, readAlong, type EpubBook, type EpubContents, type EpubLocation, type EpubNavItem, type EpubRendition, type PreparedManifest } from "./shared";

export type Chapter = { href: string; label: string; depth: number };
export type EpubPosition = { page: number; total: number; chapter: number; href: string };

export type EpubCallbacks = {
  position: (position: EpubPosition) => void;
  moved: (place: ProgressPlace, at: number) => void;
  key: (event: KeyboardEvent) => void;
  failed: (message: string) => void;
  unavailable?: (message: string) => void;
};

export type NarrationHooks = {
  playing: () => boolean;
  heardAnchor: () => string | null;
  browsing: () => void;
  readOn: () => void;
  shown: () => void;
};

export type EpubSource = ArrayBuffer | { directory: string };
export type EpubColors = { ink: string; surface: string; highlight?: string };

export const FONT_SIZES = { min: 80, max: 180, step: 10, initial: 105 } as const;
export const NARRATED_CLASS = "shelfarr-read-along-active";
const STREAMED_OUT = /^(?:audio|video)\//;
const STREAMED_SECTION_FAILED = "Part of this book couldn't be loaded from the server. Check your connection, then reload the page to keep reading.";

const SWIPE_DISTANCE = 48;
const TAP_EDGE = 0.3;

function flatten(items: EpubNavItem[], depth = 0, into: Chapter[] = []): Chapter[] {
  for (const item of items) {
    into.push({ href: item.href, label: item.label.trim(), depth });
    flatten(item.subitems ?? [], depth + 1, into);
  }
  return into;
}

function usableLocator(locator: Locator | null): Locator | null {
  const cfi = locator?.locations?.cfi;
  if (!locator?.locations || cfi === undefined || (typeof cfi === "string" && cfi !== "")) return locator;
  const { cfi: _unusable, ...locations } = locator.locations;
  return { ...locator, locations };
}

export class EpubSession {
  private readonly engine: ReaderEngine;
  private readonly viewport: HTMLElement;
  private readonly assetId: string;
  private readonly callbacks: EpubCallbacks;
  private book: EpubBook | null = null;
  private rendition: EpubRendition | null = null;
  private ready = false;
  private moves: Promise<void> = Promise.resolve();
  private epoch = 0;
  private displayFailed: ((reason: unknown) => void) | null = null;
  private failedStep: { failed: boolean } | null = null;
  private readingAnchor: string | undefined;
  private reflow: Promise<unknown> = Promise.resolve();
  private touchStart: { x: number; y: number } | null = null;
  private swiped = false;
  private active = true;
  private fontSize: number = FONT_SIZES.initial;
  private stream: string | null = null;
  private narration: NarrationHooks | null = null;
  private readonly now: () => number;

  constructor(engine: ReaderEngine, viewport: HTMLElement, assetId: string, callbacks: EpubCallbacks, now: () => number = () => Date.now()) {
    this.now = now;
    this.engine = engine;
    this.viewport = viewport;
    this.assetId = assetId;
    this.callbacks = callbacks;
  }

  async open(source: EpubSource, locator: Locator | null, colors: EpubColors): Promise<Chapter[]> {
    const { ePub, DOMPurify } = this.engine;
    const options: { replacements: "blobUrl"; requestMethod?: (url: string, type?: string) => Promise<unknown> } = { replacements: "blobUrl" };
    if (!(source instanceof ArrayBuffer)) {
      const base = new URL(source.directory, window.location.href);
      if (base.origin !== window.location.origin) throw new Error("The book must come from this server.");
      const prefix = base.pathname.endsWith("/") ? base.pathname : `${base.pathname}/`;
      options.requestMethod = async (target: string, type?: string) => {
        const resolved = new URL(target, base);
        if (resolved.origin !== base.origin || !resolved.pathname.startsWith(prefix)) throw new Error("The book resource must stay inside this book.");
        const response = await fetch(`${resolved.pathname}${resolved.search}`, { credentials: "same-origin", redirect: "error" });
        if (!response.ok) throw new Error(`Resource request failed (${response.status})`);
        if (type === "blob" || type === "binary") return response.blob();
        if (type === "json") return response.json();
        const text = await response.text();
        if (type === "xml" || type === "opf" || type === "ncx") return new DOMParser().parseFromString(text, "application/xml");
        if (type === "xhtml") return new DOMParser().parseFromString(text, "application/xhtml+xml");
        if (type === "html") return new DOMParser().parseFromString(text, "text/html");
        return text;
      };
    }
    const book = ePub(undefined, options);
    this.book = book;
    if (source instanceof ArrayBuffer) await book.open(source);
    else await this.openStreamed(book, source.directory);
    if (!this.active) return [];
    const origin = window.location.origin;
    for (const section of book.spine.spineItems) {
      const render = section.render.bind(section);
      section.render = async (...args: unknown[]) => {
        section.output = places.sanitizeSection(DOMPurify, await render(...args), { images: places.ownBookImages(book, origin), base: places.sectionBase(book, section.href, origin) });
        return section.output;
      };
    }
    this.viewport.replaceChildren();
    const rendition = book.renderTo(this.viewport, { width: "100%", height: "100%", spread: "none", allowScriptedContent: false, allowPopups: false });
    this.rendition = rendition;
    rendition.themes.default({
      body: { color: `${colors.ink} !important`, background: `${colors.surface} !important`, "font-family": "Georgia, serif !important", "line-height": "1.7 !important" },
      a: { color: "inherit" },
      ...(colors.highlight ? { [`.${NARRATED_CLASS}`]: { background: `${colors.highlight} !important`, "border-radius": "3px", "box-shadow": `0 0 0 3px ${colors.highlight}`, transition: "background-color .2s" } } : {}),
    });
    rendition.themes.fontSize(`${this.fontSize}%`);
    rendition.on("relocated", (location) => this.relocated(location));
    rendition.on("resized", () => this.reflowed());
    rendition.on("displayerror", (reason) => {
      this.displayFailed?.(reason);
      if (this.stream) this.callbacks.unavailable?.(STREAMED_SECTION_FAILED);
    });
    rendition.hooks.content.register((contents) => {
      this.bookInput(contents);
      this.narration?.shown();
    });
    const chapters = flatten((await book.loaded.navigation).toc);
    await this.restore(locator);
    this.ready = true;
    return chapters;
  }

  attach(narration: NarrationHooks | null): void {
    this.narration = narration;
  }

  elementFor(href: string, fragment: string): Element | null {
    const document = this.contentsFor(href)?.document;
    if (!document) return null;
    return document.getElementById(`user-content-${fragment}`) ?? document.getElementById(fragment);
  }

  elementCfi(href: string, element: Element): string | undefined {
    const contents = this.contentsFor(href);
    return contents ? places.elementCfi(contents, element) : undefined;
  }

  totalProgression(href: string): number | undefined {
    const book = this.book;
    const index = book?.spine.get(this.bookTarget(href))?.index;
    return book && Number.isInteger(index) ? Math.min(1, (index ?? 0) / Math.max(1, book.spine.length)) : undefined;
  }

  follow(href: string, fragment: string, still: () => boolean): Promise<void> {
    const epoch = this.epoch;
    const run = async () => {
      if (!this.active || !this.ready || epoch !== this.epoch || !still()) return;
      let element = this.elementFor(href, fragment);
      if (element && this.elementVisible(element)) return;
      if (!element) {
        await this.settled(() => this.showPlace(this.bookTarget(href)));
        element = this.elementFor(href, fragment);
        this.narration?.shown();
      }
      const cfi = element && !this.elementVisible(element) ? this.elementCfi(href, element) : undefined;
      const rendition = this.rendition;
      if (cfi && this.active && rendition) {
        await this.settled(() => rendition.display(cfi));
        this.readingAnchor = cfi;
      }
    };
    const chain = this.moves.then(() => this.afterReflow()).then(run).catch(() => undefined);
    this.moves = chain;
    return chain;
  }

  private async afterReflow(): Promise<void> {
    let pending: Promise<unknown>;
    do {
      pending = this.reflow;
      await pending;
    } while (pending !== this.reflow);
  }

  firstCueInView(prepared: PreparedManifest): number {
    const book = this.book;
    const start = this.rendition?.currentLocation()?.start;
    if (!book || !start) return -1;
    const href = this.archiveHref(start.href);
    const text = prepared.texts.indexOf(href);
    const left = this.viewport.getBoundingClientRect().left;
    let before = -1;
    if (text >= 0) {
      for (let cue = 0; cue < prepared.count; cue++) {
        if (prepared.textOf[cue] !== text) continue;
        const element = this.elementFor(href, prepared.fragments[cue] ?? "");
        if (!element) continue;
        if (this.elementVisible(element)) return cue;
        const frame = element.ownerDocument.defaultView?.frameElement;
        const rect = element.getClientRects()[0];
        if (frame && rect && frame.getBoundingClientRect().left + rect.left < left) before = cue;
      }
      if (before >= 0) return before;
    }
    const section = book.spine.get(start.href)?.index ?? 0;
    for (let cue = 0; cue < prepared.count; cue++) {
      const index = book.spine.get(this.bookTarget(readAlong.hrefOf(prepared, cue)))?.index;
      if (index !== undefined && index > section) return cue;
    }
    return -1;
  }

  destroy(): void {
    this.active = false;
    this.narration = null;
    this.ready = false;
    revokeBookBlobs(this.book);
    this.book?.destroy();
    this.book = null;
    this.rendition = null;
  }

  next(): void {
    void this.move(() => this.rendition?.next(), "Couldn't open the next page.");
  }

  previous(): void {
    void this.move(() => this.rendition?.prev(), "Couldn't open the previous page.");
  }

  chooseChapter(href: string): void {
    void this.move(() => this.showTarget(href), "This chapter couldn't be opened.");
  }

  forgetMoves(): void {
    this.epoch += 1;
  }

  showRemote(locator: Locator): Promise<void> {
    this.forgetMoves();
    const shown = this.moves.then(() => this.settled(() => this.restore(locator))).then(() => undefined);
    this.moves = shown.catch(() => undefined);
    return shown;
  }

  changeTextSize(delta: number): Promise<number> {
    const change = this.reflow.then(async () => {
      const rendition = this.rendition;
      if (!this.active || !rendition || !this.ready) return this.fontSize;
      const heard = this.narration?.heardAnchor();
      if (heard) this.readingAnchor = heard;
      const anchor = this.layoutAnchor();
      this.fontSize = Math.max(FONT_SIZES.min, Math.min(FONT_SIZES.max, this.fontSize + delta));
      rendition.themes.fontSize(`${this.fontSize}%`);
      await places.settleFrames(rendition);
      if (!this.active) return this.fontSize;
      if (anchor) await rendition.display(anchor);
      await rendition.reportLocation();
      return this.fontSize;
    });
    this.reflow = change.catch(() => undefined);
    return change;
  }

  private async openStreamed(book: EpubBook, directory: string): Promise<void> {
    const base = new URL(directory, window.location.href);
    if (base.origin !== window.location.origin) throw new Error("The book must come from this server.");
    const prefix = base.pathname.endsWith("/") ? base.pathname : `${base.pathname}/`;
    this.stream = base.href;
    const unpack = book.unpack.bind(book);
    book.unpack = (packaging) => {
      for (const [id, item] of Object.entries(packaging.manifest ?? {})) {
        const href = (item as { href?: string }).href;
        let outside = false;
        if (typeof href === "string" && href.length > 0) {
          try {
            const resolved = new URL(href, base);
            outside = resolved.origin !== base.origin || !resolved.pathname.startsWith(prefix);
          } catch {
            outside = true;
          }
        }
        if (outside || STREAMED_OUT.test(item.type ?? "") || item.type === "application/smil+xml") delete packaging.manifest?.[id];
      }
      return unpack(packaging);
    };
    await book.open(this.stream, "directory");
  }

  private elementVisible(element: Element): boolean {
    const frame = element.ownerDocument?.defaultView?.frameElement;
    const rect = element.getClientRects()[0];
    if (!frame || !rect) return false;
    const frameRect = frame.getBoundingClientRect();
    const bounds = this.viewport.getBoundingClientRect();
    const x = frameRect.left + rect.left;
    const y = frameRect.top + rect.top;
    return x >= bounds.left - 2 && x < bounds.right - 2 && y >= bounds.top - 2 && y < bounds.bottom - 2;
  }

  private archiveHref(href: string): string {
    if (!this.book) return "";
    const resolved = this.book.resolve(href);
    if (!this.stream) return resolved.replace(/^\/+/, "");
    const url = new URL(resolved, window.location.href);
    const base = new URL(this.stream);
    if (url.origin !== base.origin || !url.pathname.startsWith(base.pathname)) return "";
    try {
      return decodeURIComponent(url.pathname.slice(base.pathname.length));
    } catch {
      return "";
    }
  }

  private linkTarget(address: string): string | null {
    let url: URL;
    try {
      url = new URL(address);
    } catch {
      return null;
    }
    if (url.origin !== window.location.origin) return null;
    if (this.stream && this.book) return `${this.book.path.relative(url.pathname)}${url.hash}`;
    let path: string;
    try {
      path = decodeURIComponent(url.pathname.replace(/%23/gi, "%2523"));
    } catch {
      return null;
    }
    return `${this.bookTarget(path)}${url.hash}`;
  }

  private bookTarget(href: string): string {
    const clean = String(href).replace(/^\/+/, "");
    if (!this.book) return clean;
    const absolute = this.stream ? new URL(clean.split("/").map(encodeURIComponent).join("/"), this.stream).pathname : `/${clean}`;
    return this.book.path.relative(absolute);
  }

  private async restore(given: Locator | null): Promise<void> {
    const locator = usableLocator(given);
    await this.showLocator(locator);
    const fraction = places.restorableFraction(locator);
    const contents = fraction === null ? null : this.rendition?.getContents()[0];
    const restored = contents && fraction !== null ? places.fractionPlace(contents, fraction) : null;
    if (restored) await this.showPlace(restored);
  }

  private async showLocator(locator: Locator | null): Promise<void> {
    const cfi = locator?.locations?.cfi;
    if (typeof cfi === "string" && cfi) return this.showPlace(cfi);
    const target = locator?.href ? this.bookTarget(locator.href) : undefined;
    await this.showPlace(target);
    const fragment = places.fragmentOf(locator);
    if (!target || !fragment || !this.active || !locator) return;
    await this.showElement(this.contentsFor(locator.href), fragment);
  }

  private async showTarget(href: string): Promise<void> {
    const hash = href.indexOf("#");
    if (hash < 0) return this.showPlace(href);
    const step = this.failedStep;
    await this.showPlace(href.slice(0, hash));
    if (step?.failed) return;
    const rendition = this.rendition;
    const index = rendition?.currentLocation()?.start?.index;
    const contents = rendition?.getContents().find((item) => item.sectionIndex === index) ?? null;
    await this.showElement(contents, decodeURIComponent(href.slice(hash + 1)));
  }

  private async showElement(contents: EpubContents | null, fragment: string): Promise<void> {
    if (!contents || !fragment || !this.active) return;
    const element = contents.document.getElementById(`user-content-${fragment}`) ?? contents.document.getElementById(fragment);
    if (element) await this.showPlace(places.elementCfi(contents, element));
  }

  private contentsFor(href: string): EpubContents | null {
    const book = this.book;
    const rendition = this.rendition;
    if (!book || !rendition) return null;
    return (
      rendition.getContents().find((contents) => {
        const section = book.spine.get(contents.sectionIndex);
        return section !== null && this.archiveHref(section.href) === href;
      }) ?? null
    );
  }

  private async showPlace(target: string | undefined): Promise<void> {
    const rendition = this.rendition;
    const step = this.failedStep;
    if (!rendition || step?.failed) return;
    await rendition.display(target);
    if (step?.failed) return;
    if (target && this.active) {
      await places.settleFrames(rendition);
      if (this.active && !step?.failed) await rendition.display(target);
    }
    if (this.active && !step?.failed) {
      const cfi = typeof target === "string" && target.startsWith("epubcfi(") ? target : this.pageCfi();
      if (cfi) this.readingAnchor = cfi;
    }
  }

  private pageCfi(location?: EpubLocation): string | undefined {
    const rendition = this.rendition;
    if (!rendition) return undefined;
    return places.pageCfi(rendition, this.viewport, location ?? rendition.currentLocation());
  }

  private layoutAnchor(): string | undefined {
    return this.readingAnchor ?? this.rendition?.location?.start?.cfi ?? this.rendition?.currentLocation()?.start?.cfi;
  }

  private reflowed(): void {
    if (!this.ready) return;
    const anchor = this.layoutAnchor();
    if (!anchor) return;
    this.reflow = this.reflow.then(() => (this.active ? this.showPlace(this.narration?.heardAnchor() ?? anchor) : undefined)).catch(() => undefined);
  }

  private move(step: () => Promise<unknown> | undefined, message: string): Promise<void> {
    const started = this.now();
    const epoch = this.epoch;
    const run = this.moves.then(async () => {
      try {
        await this.afterReflow();
        if (!this.active || !this.ready || epoch !== this.epoch) return;
        if (this.narration?.playing()) this.narration.browsing();
        const before = this.pageCfi();
        await this.settled(step);
        if (this.active) this.reached(before, started, epoch === this.epoch);
      } catch {
        if (this.active) this.callbacks.failed(message);
      }
    });
    this.moves = run;
    return run;
  }

  private settled(step: () => Promise<unknown> | undefined): Promise<unknown> {
    const marker = { failed: false };
    this.failedStep = marker;
    let failed: ((reason: unknown) => void) | null = null;
    return new Promise((resolve, reject) => {
      failed = (reason) => {
        marker.failed = true;
        reject(reason);
      };
      this.displayFailed = failed;
      Promise.resolve(step()).then(resolve, reject);
    }).finally(() => {
      if (this.displayFailed === failed) this.displayFailed = null;
      if (this.failedStep === marker) this.failedStep = null;
    });
  }

  private reached(before: string | undefined, at: number, current: boolean): void {
    const book = this.book;
    const location = this.rendition?.currentLocation();
    const start = location?.start;
    const cfi = this.pageCfi(location);
    if (!book || !start || !cfi || (!current && cfi === before)) return;
    this.readingAnchor = cfi;
    if (!current || cfi === before || this.narration?.playing()) return;
    this.narration?.readOn();
    const { fraction, total } = places.pageProgression(start, book.spine.length);
    this.callbacks.moved({ asset_id: this.assetId, locator: { href: this.archiveHref(start.href), type: "application/xhtml+xml", locations: { progression: fraction, totalProgression: total, cfi } } }, at);
  }

  private relocated(location: EpubLocation): void {
    if (!this.active || !this.book) return;
    const start = location.start;
    this.callbacks.position({ page: start.displayed.page, total: start.displayed.total, chapter: start.index + 1, href: start.href });
  }

  private bookInput(contents: EpubContents): void {
    const document = contents.document;
    const frame = contents.window.frameElement;
    frame?.setAttribute("title", "Book text");
    document.addEventListener("keydown", (event) => this.callbacks.key(event));
    for (const link of document.querySelectorAll("a[href], a[xlink\\:href]")) {
      const anchor = link as HTMLAnchorElement;
      anchor.onclick = (event) => {
        event.preventDefault();
        const raw = anchor.getAttribute("href") ?? anchor.getAttribute("xlink:href") ?? "";
        const target = raw ? this.linkTarget(new URL(raw, document.baseURI).href) : null;
        if (target) void this.move(() => this.showTarget(target), "This link couldn't be opened.");
        return false;
      };
    }
    document.addEventListener("click", (event) => {
      if ((event.target as Element | null)?.closest?.("a[href], a[xlink\\:href]")) return;
      if (this.swiped) {
        this.swiped = false;
        return;
      }
      const selection = contents.window.getSelection();
      if (selection && !selection.isCollapsed) return;
      const bounds = this.viewport.getBoundingClientRect();
      const x = (frame?.getBoundingClientRect().left ?? 0) + event.clientX - bounds.left;
      const zone = x / Math.max(1, bounds.width);
      if (zone < TAP_EDGE) this.previous();
      else if (zone > 1 - TAP_EDGE) this.next();
    });
    document.addEventListener(
      "touchstart",
      (event) => {
        const touch = event.changedTouches[0];
        this.touchStart = touch ? { x: touch.clientX, y: touch.clientY } : null;
      },
      { passive: true },
    );
    document.addEventListener(
      "touchend",
      (event) => {
        const touch = event.changedTouches[0];
        const start = this.touchStart;
        this.touchStart = null;
        if (!touch || !start) return;
        const dx = touch.clientX - start.x;
        const dy = touch.clientY - start.y;
        const selection = contents.window.getSelection();
        if (Math.abs(dx) < SWIPE_DISTANCE || Math.abs(dx) < Math.abs(dy) * 1.5 || (selection && !selection.isCollapsed)) return;
        this.swiped = true;
        setTimeout(() => {
          this.swiped = false;
        }, 400);
        if (dx < 0) this.next();
        else this.previous();
      },
      { passive: true },
    );
  }
}

function revokeBookBlobs(book: EpubBook | null): void {
  if (!book) return;
  const internal = book as unknown as { resources?: { replacementUrls?: unknown[] }; archive?: { urlCache?: Record<string, unknown> } };
  const urls = new Set<string>();
  for (const url of internal.resources?.replacementUrls ?? []) if (typeof url === "string" && url.startsWith("blob:")) urls.add(url);
  for (const url of Object.values(internal.archive?.urlCache ?? {})) if (typeof url === "string" && url.startsWith("blob:")) urls.add(url);
  for (const url of urls) URL.revokeObjectURL(url);
}
