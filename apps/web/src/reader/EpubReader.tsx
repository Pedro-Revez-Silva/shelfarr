import { useEffect, useRef, useState } from "react";
import type { Locator, ProgressPlace, ReadAlongSummary, ReaderAsset, StoredProgress } from "../contract";
import { Loading } from "../components/States";
import { useServices } from "../services";
import { EngineError, loadEngine } from "./engine";
import { EpubSession, FONT_SIZES, type Chapter, type EpubColors, type EpubPosition, type EpubSource } from "./epub";
import { pageKey, playKey } from "./keys";
import { fetchBook, ReaderFailure } from "./media";
import { NarrationControls, NarrationPill } from "./NarrationControls";
import { describeNarration, loadManifest, narratedSummary, narrationNote, NarrationSession, NarrationUnavailable } from "./narration";
import { LEAVE_WAIT_MS, ProgressSession, type ProgressPort } from "./progress";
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

function themeColors(narrated: boolean): EpubColors {
  const style = getComputedStyle(document.body);
  const colors = { ink: style.getPropertyValue("--ink").trim(), surface: style.getPropertyValue("--surface").trim() };
  return narrated ? { ...colors, highlight: style.getPropertyValue("--accent-soft").trim() } : colors;
}

function failureText(error: unknown): string {
  if (error instanceof ReaderFailure || error instanceof EngineError || error instanceof NarrationUnavailable) return error.message;
  return "This EPUB couldn't be opened.";
}

const NO_FLUSH = () => undefined;

function currentChapter(chapters: Chapter[], position: EpubPosition | null): string {
  if (!position) return "";
  return chapters.find((chapter) => chapter.href.split("#")[0] === position.href)?.href ?? "";
}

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
  const [textSize, setTextSize] = useState<number>(FONT_SIZES.initial);
  const assetId = asset.id;
  const assetUrl = asset.url;
  const assetSize = asset.size_bytes;
  const [initial] = useState(() => start);
  const [load] = useState(() => source);
  const [taken, setTaken] = useState<OfferedPlace | null>(null);
  const offered = offer && offer !== taken ? offer : null;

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
      const list = await opened.open(input, initial, themeColors(prepared !== null));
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
          storage: safeStorage(),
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
  }, [assetId, assetUrl, assetSize, engine, guard, initial, load, record, flush, api, plan, pairedProgress]);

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
  const changeSize = (delta: number) => {
    void session.current?.changeTextSize(delta).then(setTextSize, () => setFailure("Text size couldn't be changed. Try again."));
  };
  return (
    <section className="epub" aria-label="Book">
      <div className="reader-toolbar">
        <label className="reader-field">
          <span>Chapter</span>
          <select value={currentChapter(chapters, position)} disabled={!ready || chapters.length === 0} onChange={(event) => session.current?.chooseChapter(event.currentTarget.value)}>
            {currentChapter(chapters, position) === "" ? <option value="">—</option> : null}
            {chapters.map((chapter) => (
              <option key={`${chapter.href}-${chapter.depth}-${chapter.label}`} value={chapter.href}>
                {`${"— ".repeat(chapter.depth)}${chapter.label}`}
              </option>
            ))}
          </select>
        </label>
        <div className="text-size" role="group" aria-label="Text size">
          <button type="button" className="button" disabled={!ready || textSize <= FONT_SIZES.min} onClick={() => changeSize(-FONT_SIZES.step)}>
            Smaller
          </button>
          <span className="text-size-value">{textSize}%</span>
          <button type="button" className="button" disabled={!ready || textSize >= FONT_SIZES.max} onClick={() => changeSize(FONT_SIZES.step)}>
            Larger
          </button>
        </div>
      </div>
      {notice ? (
        <p className="notice reader-notice" role="note">
          {notice}
        </p>
      ) : null}
      {offered && ready ? (
        <div className="notice reader-notice reader-offer" role="note">
          <p>{offered.text}</p>
          <button
            type="button"
            className="button"
            onClick={() => {
              setTaken(offered);
              showChosen(offered.locator, null, "Couldn't open the place saved on this device.");
            }}
          >
            {offered.action}
          </button>
        </div>
      ) : null}
      {plan.summary ? <audio ref={audio} preload="metadata" hidden /> : null}
      {narrated ? <NarrationControls session={narrated.session} description={narrated.description} pairedTitle={plan.setup?.audiobook?.title ?? null} /> : null}
      {plan.note || narrationProblem ? (
        <p className="notice reader-notice" role="note">
          {plan.note ?? narrationProblem}
        </p>
      ) : null}
      {unavailable || failure ? (
        <p className="form-error reader-error" role="alert">
          {unavailable ?? failure}
        </p>
      ) : null}
      <div className="epub-stage">
        <div className="epub-viewport" ref={viewport} />
        {phase === "opening" ? (
          <div className="epub-opening">
            <Loading label="Opening your book…" />
          </div>
        ) : null}
      </div>
      <div className="page-controls">
        <button type="button" className="button" disabled={!ready} onClick={() => session.current?.previous()}>
          <span aria-hidden="true">←</span> Previous page
        </button>
        <p className="epub-location" aria-live="polite">
          {position ? `Page ${position.page} of ${position.total} · Chapter ${position.chapter}` : ready ? "" : "Opening…"}
        </p>
        {narrated ? <NarrationPill session={narrated.session} /> : null}
        <button type="button" className="button" disabled={!ready} onClick={() => session.current?.next()}>
          Next page <span aria-hidden="true">→</span>
        </button>
      </div>
    </section>
  );
}

function safeStorage(): Storage | null {
  try {
    return window.localStorage;
  } catch {
    return null;
  }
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
