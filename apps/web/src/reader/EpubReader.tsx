import { useEffect, useId, useRef, useState, type CSSProperties, type ReactNode, type RefObject } from "react";
import type { Locator, ProgressPlace, ReadAlongSummary, ReaderAsset, StoredProgress } from "../contract";
import { Loading } from "../components/States";
import { useServices } from "../services";
import { FONT_CHOICES, READING_THEMES, SPACING_CHOICES, readAppearance, storage, themeColors, writeAppearance, type Appearance, type ReadingTheme } from "./appearance";
import { EngineError, loadEngine } from "./engine";
import { EpubSession, FONT_SIZES, type Chapter, type EpubPosition, type EpubSource, type FontChoice, type SpacingChoice } from "./epub";
import { ChevronIcon, CloseIcon, FullscreenIcon, ListIcon } from "./icons";
import { pageKey, playKey } from "./keys";
import { fetchBook, ReaderFailure } from "./media";
import { NarrationControls, NarrationPill } from "./NarrationControls";
import { describeNarration, loadManifest, narratedSummary, narrationNote, NarrationSession, NarrationUnavailable } from "./narration";
import { LEAVE_WAIT_MS, ProgressSession, type ProgressPort } from "./progress";
import { Popover } from "./Popover";
import { ReaderTools, StatusHost } from "./ReaderFrame";
import type { PreparedManifest } from "./shared";

export const WEB_EBOOK_LIMIT = 32 * 1024 * 1024;

type Props = {
  asset: ReaderAsset;
  start: Locator | null;
  savedElsewhere: boolean;
  engine: string;
  record: (place: ProgressPlace, at?: number) => string | null | void;
  registerPlace: (show: ((progress: StoredProgress) => void) | null) => void;
  source?: (signal: AbortSignal) => Promise<ArrayBuffer>;
  offer?: OfferedPlace | null;
  narration?: NarrationSetup | null;
  flush?: (options?: { keepalive?: boolean }) => void;
  registerLeave?: (leave: (() => void | Promise<void>) | null) => void;
  registerSettle?: (settle: (() => void) | null) => void;
  pairedProgress?: PairedProgress;
};

export type PairedProgress = (audiobook: { id: string; progress: StoredProgress | null }, assets: ReadonlySet<string>) => ProgressPort;

export type NarrationSetup = {
  summary: ReadAlongSummary;
  audiobook: { id: string; title: string; progress: StoredProgress | null } | null;
  observedAt: string | null;
};

type Narrated = { session: NarrationSession; description: string };

export type OfferedPlace = { text: string; action: string; locator: Locator };

function openingNotice(savedElsewhere: boolean): string | null {
  if (!savedElsewhere) return null;
  return "Your saved place is in another file or an earlier edition of this book, so this EPUB opens at its beginning. That place is kept until you turn a page here.";
}

function failureText(error: unknown): string {
  if (error instanceof ReaderFailure || error instanceof EngineError || error instanceof NarrationUnavailable) return error.message;
  return "This EPUB couldn't be opened.";
}

const NO_FLUSH = () => undefined;

function currentChapter(chapters: Chapter[], position: EpubPosition | null): Chapter | null {
  if (!position) return null;
  return chapters.find((chapter) => chapter.href.split("#")[0] === position.href) ?? null;
}

function locationText(position: EpubPosition): string {
  return `Page ${position.page} of ${position.total} · Chapter ${position.chapter}`;
}

const THEME_NAMES: Record<ReadingTheme, string> = { auto: "Match app", light: "Light", sepia: "Sepia", dark: "Dark" };
const FONT_NAMES: Record<FontChoice, string> = { publisher: "Publisher", serif: "Serif", sans: "Sans" };
const SPACING_NAMES: Record<SpacingChoice, string> = { compact: "Compact", comfortable: "Comfortable", relaxed: "Relaxed" };

export function EpubReader({ asset, start, savedElsewhere, engine, record, registerPlace, source, offer, narration: setup, flush = NO_FLUSH, registerLeave, registerSettle, pairedProgress }: Props) {
  const { api, guard } = useServices();
  const audio = useRef<HTMLAudioElement>(null);
  const [narrated, setNarrated] = useState<Narrated | null>(null);
  const [narrationProblem, setNarrationProblem] = useState<string | null>(null);
  const [plan] = useState(() => {
    const summary = source ? null : narratedSummary(setup?.summary);
    return { summary, setup: setup ?? null, note: source ? null : narrationNote(setup?.summary) };
  });
  const viewport = useRef<HTMLDivElement>(null);
  const session = useRef<EpubSession | null>(null);
  const [phase, setPhase] = useState<"opening" | "ready" | "failed">("opening");
  const [chapters, setChapters] = useState<Chapter[]>([]);
  const [position, setPosition] = useState<EpubPosition | null>(null);
  const [failure, setFailure] = useState<string | null>(null);
  const [unavailable, setUnavailable] = useState<string | null>(null);
  const [appearance, setAppearance] = useState<Appearance>(() => readAppearance(storage()));
  const latestAppearance = useRef(appearance);
  const [initialAppearance] = useState(() => appearance);
  const [tocOpen, setTocOpen] = useState(false);
  const [dismissed, setDismissed] = useState<string[]>([]);
  const assetId = asset.id;
  const assetUrl = asset.url;
  const assetSize = asset.size_bytes;
  const [initial] = useState(() => start);
  const [load] = useState(() => source);
  const [taken, setTaken] = useState<OfferedPlace | null>(null);
  const offered = offer && offer !== taken ? offer : null;
  const tocId = useId();
  const tocToggle = useRef<HTMLButtonElement>(null);

  useEffect(() => {
    const element = viewport.current;
    if (!element) return;
    const controller = new AbortController();
    let opened: EpubSession | null = null;
    let narration: NarrationSession | null = null;
    let paired: ProgressPort | null = null;
    let cancelled = false;
    const bookSource = async (): Promise<{ input: EpubSource; prepared: PreparedManifest | null }> => {
      if (plan.summary) {
        try {
          const prepared = await loadManifest(plan.summary, assetId, guard, controller.signal);
          return { input: { directory: prepared.resourcesUrl }, prepared };
        } catch (error) {
          if (!(error instanceof NarrationUnavailable) || assetSize > WEB_EBOOK_LIMIT) throw error;
          setNarrationProblem(`${error.message} Reading works as usual.`);
        }
      }
      if (assetSize > WEB_EBOOK_LIMIT) throw new ReaderFailure("This ebook is larger than the web reader's 32 MiB limit. Use a native Shelfarr app to read it.");
      return { input: await (load ? load(controller.signal) : fetchBook(assetUrl, guard, controller.signal)), prepared: null };
    };
    const open = async () => {
      const [loaded, { input, prepared }] = await Promise.all([loadEngine(engine), bookSource()]);
      if (cancelled) return;
      opened = new EpubSession(loaded, element, assetId, {
        position: setPosition,
        moved: record,
        key: (event) => readerKey(event, opened, narration),
        failed: setFailure,
        unavailable: setUnavailable,
      });
      session.current = opened;
      const list = await opened.open(input, initial, themeColors(initialAppearance.theme, prepared !== null), { fontSize: initialAppearance.fontSize, font: initialAppearance.font, spacing: initialAppearance.spacing });
      if (cancelled) return;
      if (prepared && audio.current) {
        const audiobook = plan.setup?.audiobook ?? null;
        const pairedId = audiobook?.id;
        const pairedAssets = new Set(prepared.audio.flatMap((track) => (track.asset_id ? [track.asset_id] : [])));
        paired =
          prepared.source === "imported" && audiobook && pairedId
            ? (pairedProgress?.({ id: pairedId, progress: audiobook.progress }, pairedAssets) ??
              new ProgressSession({
                write: (body, options) => api.saveProgress(pairedId, body, options),
                guard,
                assets: pairedAssets,
                saved: audiobook.progress,
              }))
            : null;
        narration = new NarrationSession({
          prepared,
          audio: audio.current,
          text: opened,
          assetId,
          record,
          flush,
          paired: paired && audiobook ? { ...audiobook, session: paired } : null,
          storage: storage(),
        });
        opened.attach(narration);
        setNarrated({ session: narration, description: describeNarration(prepared, audiobook) });
      }
      setChapters(list);
      setPhase("ready");
      void narration?.place(initial, plan.setup?.observedAt ?? null);
    };
    open().catch((error: unknown) => {
      if (cancelled || (error instanceof DOMException && error.name === "AbortError")) return;
      setFailure(failureText(error));
      setPhase("failed");
    });
    return () => {
      cancelled = true;
      controller.abort();
      narration?.close();
      const departing = paired;
      void departing?.drain(LEAVE_WAIT_MS).finally(() => departing.stop());
      opened?.destroy();
      session.current = null;
      setNarrated(null);
    };
  }, [assetId, assetUrl, assetSize, engine, guard, initial, load, record, flush, api, plan, pairedProgress, initialAppearance]);

  const narrator = narrated?.session ?? null;

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => readerKey(event, session.current, narrator);
    document.addEventListener("keydown", onKey);
    return () => document.removeEventListener("keydown", onKey);
  }, [narrator]);

  useEffect(() => {
    if (!narrator) return;
    registerSettle?.(() => narrator.leave());
    registerLeave?.(() => narrator.depart(LEAVE_WAIT_MS));
    return () => {
      registerSettle?.(null);
      registerLeave?.(null);
    };
  }, [narrator, registerLeave, registerSettle]);

  useEffect(() => {
    registerPlace((progress) => {
      narrator?.holdForPlace();
      session.current?.forgetMoves();
      if (progress.asset_id !== assetId || !progress.locator) return;
      showChosen(progress.locator, progress.observed_at, "Couldn't open the other device's place.");
    });
    return () => registerPlace(null);
  }, [registerPlace, assetId, narrator]);

  const showChosen = (locator: Locator, observedAt: string | null, failed: string) => {
    const text = session.current;
    if (!text) return;
    const show = () => text.showRemote(locator);
    const shown = narrator ? narrator.place(locator, observedAt, show) : show().then(() => true);
    void shown.then((ok) => (ok ? undefined : setFailure(failed)), () => setFailure(failed));
  };

  const ready = phase === "ready";
  const notice = openingNotice(savedElsewhere);
  const narratedNow = narrated !== null;
  const theme = appearance.theme;

  useEffect(() => {
    if (!ready) return;
    const apply = () => session.current?.changeColors(themeColors(theme, narratedNow));
    apply();
    if (theme !== "auto" || typeof window.matchMedia !== "function") return;
    const scheme = window.matchMedia("(prefers-color-scheme: dark)");
    scheme.addEventListener?.("change", apply);
    return () => scheme.removeEventListener?.("change", apply);
  }, [ready, theme, narratedNow]);

  const remember = (change: Partial<Appearance>) => {
    const next = { ...latestAppearance.current, ...change };
    latestAppearance.current = next;
    setAppearance(next);
    writeAppearance(storage(), next);
  };
  const changeSize = (delta: number) => {
    void session.current?.changeTextSize(delta).then(
      (fontSize) => remember({ fontSize }),
      () => setFailure("Text size couldn't be changed. Try again."),
    );
  };
  const changeTypography = (change: Partial<Pick<Appearance, "font" | "spacing">>) => {
    remember(change);
    void session.current?.changeTypography(change).catch(() => setFailure("The text style couldn't be changed. Try again."));
  };
  const chapter = currentChapter(chapters, position);
  const readAlongNote = plan.note ?? narrationProblem;
  const notes = [notice ? { key: "elsewhere", text: notice } : null, readAlongNote ? { key: "read-along", text: readAlongNote } : null].filter((entry): entry is { key: string; text: string } => entry !== null && !dismissed.includes(entry.key));
  return (
    <section className="epub" aria-label="Book" data-reading-theme={theme}>
      <ReaderTools>
        <button ref={tocToggle} type="button" className="reader-pill" aria-label="Contents" title="Contents" aria-expanded={tocOpen} aria-controls={`${tocId}`} disabled={!ready || chapters.length === 0} onClick={() => setTocOpen((open) => !open)}>
          <ListIcon />
          <span className="reader-pill-text">Contents</span>
        </button>
        <Popover label="Appearance" trigger={<span className="reader-aa" aria-hidden="true">Aa</span>} panelClassName="appearance-panel">
          <AppearancePanel appearance={appearance} ready={ready} onTheme={(next) => remember({ theme: next })} onSize={changeSize} onTypography={changeTypography} />
        </Popover>
        <FullscreenToggle />
      </ReaderTools>
      {notes.length > 0 || (offered && ready) || unavailable || failure ? (
        <div className="reader-notes">
          {notes.map((entry) => (
            <Note key={entry.key} onDismiss={() => setDismissed((keys) => [...keys, entry.key])}>
              {entry.text}
            </Note>
          ))}
          {offered && ready ? (
            <div className="reader-chip reader-offer" role="note">
              <p>{offered.text}</p>
              <button
                type="button"
                className="button button--subtle"
                onClick={() => {
                  setTaken(offered);
                  showChosen(offered.locator, null, "Couldn't open the place saved on this device.");
                }}
              >
                {offered.action}
              </button>
            </div>
          ) : null}
          {unavailable || failure ? (
            <p className="form-error reader-error" role="alert">
              {unavailable ?? failure}
            </p>
          ) : null}
        </div>
      ) : null}
      {plan.summary ? <audio ref={audio} preload="metadata" hidden /> : null}
      {narrated ? <NarrationControls session={narrated.session} description={narrated.description} pairedTitle={plan.setup?.audiobook?.title ?? null} /> : null}
      <div className="epub-stage">
        <div className="epub-viewport" ref={viewport} />
        {phase === "opening" ? (
          <div className="epub-opening">
            <Loading label="Opening your book…" />
          </div>
        ) : null}
        <TableOfContents
          id={tocId}
          open={tocOpen}
          chapters={chapters}
          current={chapter}
          opener={tocToggle}
          onClose={() => setTocOpen(false)}
          onChoose={(href) => {
            setTocOpen(false);
            session.current?.chooseChapter(href);
          }}
        />
      </div>
      <div className="page-controls">
        <button type="button" className="page-turn" aria-label="Previous page" title="Previous page" disabled={!ready} onClick={() => session.current?.previous()}>
          <ChevronIcon direction="left" />
        </button>
        <div className="page-progress">
          <p className="epub-location" aria-live="polite">
            {position ? locationText(position) : ready ? "" : "Opening…"}
          </p>
          <span className="page-progress-track" aria-hidden="true">
            <span className="page-progress-fill" style={{ "--progress": `${Math.round((position?.progress ?? 0) * 1000) / 10}%` } as CSSProperties} />
          </span>
        </div>
        {narrated ? <NarrationPill session={narrated.session} /> : null}
        <StatusHost className="page-status" />
        <button type="button" className="page-turn" aria-label="Next page" title="Next page" disabled={!ready} onClick={() => session.current?.next()}>
          <ChevronIcon direction="right" />
        </button>
      </div>
    </section>
  );
}

function Note({ children, onDismiss }: { children: ReactNode; onDismiss: () => void }) {
  return (
    <div className="reader-chip">
      <p role="note">{children}</p>
      <button type="button" className="reader-icon-button" aria-label="Dismiss this note" title="Dismiss" onClick={onDismiss}>
        <CloseIcon />
      </button>
    </div>
  );
}

function AppearancePanel({ appearance, ready, onTheme, onSize, onTypography }: { appearance: Appearance; ready: boolean; onTheme: (theme: ReadingTheme) => void; onSize: (delta: number) => void; onTypography: (change: Partial<Pick<Appearance, "font" | "spacing">>) => void }) {
  return (
    <div className="appearance">
      <fieldset className="appearance-group">
        <legend>Theme</legend>
        <div className="appearance-themes">
          {READING_THEMES.map((choice) => (
            <button key={choice} type="button" className={`appearance-theme appearance-theme--${choice}`} aria-pressed={appearance.theme === choice} onClick={() => onTheme(choice)}>
              <span className="appearance-swatch" aria-hidden="true">
                Aa
              </span>
              {THEME_NAMES[choice]}
            </button>
          ))}
        </div>
      </fieldset>
      <fieldset className="appearance-group">
        <legend>Text size</legend>
        <div className="text-size" role="group" aria-label="Text size">
          <button type="button" className="reader-pill" aria-label="Smaller text" disabled={!ready || appearance.fontSize <= FONT_SIZES.min} onClick={() => onSize(-FONT_SIZES.step)}>
            <span aria-hidden="true">A−</span>
          </button>
          <span className="text-size-value">{appearance.fontSize}%</span>
          <button type="button" className="reader-pill" aria-label="Larger text" disabled={!ready || appearance.fontSize >= FONT_SIZES.max} onClick={() => onSize(FONT_SIZES.step)}>
            <span aria-hidden="true" className="text-size-large">
              A+
            </span>
          </button>
        </div>
      </fieldset>
      <fieldset className="appearance-group">
        <legend>Font</legend>
        <div className="segmented">
          {FONT_CHOICES.map((choice) => (
            <button key={choice} type="button" className={`segment segment--${choice}`} aria-pressed={appearance.font === choice} disabled={!ready} onClick={() => onTypography({ font: choice })}>
              {FONT_NAMES[choice]}
            </button>
          ))}
        </div>
      </fieldset>
      <fieldset className="appearance-group">
        <legend>Line spacing</legend>
        <div className="segmented">
          {SPACING_CHOICES.map((choice) => (
            <button key={choice} type="button" className="segment" aria-pressed={appearance.spacing === choice} disabled={!ready} onClick={() => onTypography({ spacing: choice })}>
              {SPACING_NAMES[choice]}
            </button>
          ))}
        </div>
      </fieldset>
    </div>
  );
}

function TableOfContents({ id, open, chapters, current, opener, onClose, onChoose }: { id: string; open: boolean; chapters: Chapter[]; current: Chapter | null; opener: RefObject<HTMLButtonElement | null>; onClose: () => void; onChoose: (href: string) => void }) {
  const panel = useRef<HTMLElement>(null);
  const closing = useRef(onClose);
  closing.current = onClose;
  useEffect(() => {
    if (!open) return;
    const toggle = opener.current;
    const target = panel.current?.querySelector<HTMLElement>("[aria-current='true']") ?? panel.current?.querySelector<HTMLElement>(".toc-entry");
    target?.focus();
    const escape = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      event.preventDefault();
      closing.current();
    };
    document.addEventListener("keydown", escape);
    return () => {
      document.removeEventListener("keydown", escape);
      if (toggle?.isConnected) toggle.focus();
    };
  }, [open, opener]);
  return (
    <nav ref={panel} id={id} className="toc" aria-label="Table of contents" hidden={!open}>
      <div className="toc-header">
        <h2>Contents</h2>
        <button type="button" className="reader-icon-button" aria-label="Close contents" onClick={onClose}>
          <CloseIcon />
        </button>
      </div>
      <ol className="toc-list">
        {chapters.map((entry) => (
          <li key={`${entry.href}-${entry.depth}-${entry.label}`}>
            <button type="button" className="toc-entry" style={{ "--depth": entry.depth } as CSSProperties} aria-current={entry === current ? "true" : undefined} onClick={() => onChoose(entry.href)}>
              {entry.label}
            </button>
          </li>
        ))}
      </ol>
    </nav>
  );
}

function FullscreenToggle() {
  const supported = typeof document !== "undefined" && document.fullscreenEnabled === true && typeof document.documentElement.requestFullscreen === "function";
  const [active, setActive] = useState(() => supported && Boolean(document.fullscreenElement));
  useEffect(() => {
    if (!supported) return;
    const change = () => setActive(Boolean(document.fullscreenElement));
    document.addEventListener("fullscreenchange", change);
    return () => document.removeEventListener("fullscreenchange", change);
  }, [supported]);
  if (!supported) return null;
  const toggle = () => {
    const request = document.fullscreenElement ? document.exitFullscreen() : document.documentElement.requestFullscreen();
    void request?.catch(() => undefined);
  };
  return (
    <button type="button" className="reader-pill" aria-label={active ? "Exit full screen" : "Full screen"} aria-pressed={active} title={active ? "Exit full screen" : "Full screen"} onClick={toggle}>
      <FullscreenIcon active={active} />
    </button>
  );
}

function readerKey(event: KeyboardEvent, session: EpubSession | null, narration: NarrationSession | null) {
  if (narration && playKey(event)) {
    event.preventDefault();
    void narration.toggle();
    return;
  }
  turnWithKey(event, session);
}

function turnWithKey(event: KeyboardEvent, session: EpubSession | null) {
  if (!session) return;
  const direction = pageKey(event);
  if (!direction) return;
  event.preventDefault();
  if (direction === "next") session.next();
  else session.previous();
}
