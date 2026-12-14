import { useEffect, useId, useMemo, useRef, useState, useSyncExternalStore, type CSSProperties, type FormEvent, type ReactNode } from "react";
import { coverStyles, type ProgressPlace, type ReaderPublication, type StoredProgress } from "../contract";
import { Cover } from "../components/Cover";
import { useServices } from "../services";
import { AudioSession, PLAYBACK_RATES, type AudioState } from "./audio";
import { bookRemaining, chapterName, parseClock, segmentAt, trackChapters, type Chapter, type Segment } from "./chapters";
import { ClockIcon, CloseIcon, GaugeIcon, ListIcon, MoonIcon, NextIcon, PauseIcon, PlayIcon, PreviousIcon, SkipIcon, VolumeIcon } from "./icons";
import { pageKey, playKey } from "./keys";
import { Popover } from "./Popover";
import { clockTime } from "./progress";
import { StatusHost } from "./ReaderFrame";
import { SLEEP_MINUTES, SleepTimer, systemClock, type SleepClock, type SleepState } from "./sleep";

type Props = {
  publication: ReaderPublication;
  record: (place: ProgressPlace) => void;
  flush: () => void;
  registerPlace: (show: ((progress: StoredProgress) => void) | null) => void;
  registerLeave: (leave: (() => void) | null) => void;
  registerSettle?: (settle: (() => void) | null) => void;
  clock?: SleepClock;
};

const RESTART_WINDOW = 3;

export function AudioPlayer({ publication, record, flush, registerPlace, registerLeave, registerSettle, clock = systemClock }: Props) {
  const { revalidate } = useServices();
  const audio = useRef<HTMLAudioElement>(null);
  const [session, setSession] = useState<AudioSession | null>(null);

  useEffect(() => {
    const element = audio.current;
    if (!element) return;
    const created = new AudioSession(element, publication.assets, publication.progress, { record, flush, failed: revalidate });
    setSession(created);
    const leave = () => created.settle();
    window.addEventListener("pagehide", leave);
    return () => {
      window.removeEventListener("pagehide", leave);
      created.settle();
      flush();
      created.destroy();
      setSession(null);
    };
  }, [publication, record, flush, revalidate]);

  useEffect(() => {
    if (!session) return;
    const onKey = (event: KeyboardEvent) => {
      if (playKey(event)) {
        event.preventDefault();
        session.toggle();
        return;
      }
      const direction = pageKey(event);
      if (!direction || event.shiftKey || event.key.startsWith("Page")) return;
      event.preventDefault();
      if (direction === "next") session.skipForward();
      else session.skipBack();
    };
    document.addEventListener("keydown", onKey);
    return () => document.removeEventListener("keydown", onKey);
  }, [session]);

  useEffect(() => {
    if (!session) return;
    registerPlace((progress) => session.showRemote(progress));
    registerSettle?.(() => session.settle());
    registerLeave(() => {
      session.settle();
      session.pause();
    });
    return () => {
      registerPlace(null);
      registerSettle?.(null);
      registerLeave(null);
    };
  }, [registerPlace, registerLeave, registerSettle, session]);

  return (
    <section className="player" aria-label="Audiobook player">
      <audio ref={audio} preload="metadata" />
      {session ? (
        <PlayerControls session={session} publication={publication} clock={clock} />
      ) : (
        <div className="player-stage">
          <div className="player-deck">
            <PlayerHeading publication={publication} />
          </div>
        </div>
      )}
    </section>
  );
}

function coverStyleFor(publication: ReaderPublication): (typeof coverStyles)[number] {
  if (publication.cover_style) return publication.cover_style;
  let sum = 0;
  for (const character of publication.id) sum = (sum + character.charCodeAt(0)) % coverStyles.length;
  return coverStyles[sum] ?? "clay";
}

function PlayerHeading({ publication, children }: { publication: ReaderPublication; children?: ReactNode }) {
  return (
    <div className="player-heading">
      <div className="player-art">
        <Cover publication={{ title: publication.title, author: publication.author, book_type: "audiobook", cover: { url: publication.cover_url ?? null, style: coverStyleFor(publication) } }} />
      </div>
      <div className="player-meta">
        <h1 id="reader-heading" className="player-title">
          {publication.title}
        </h1>
        {publication.author ? <p className="player-author">{publication.author}</p> : null}
        {children}
      </div>
    </div>
  );
}

function stateLabel(state: AudioState): string {
  if (state.problem === "load") return "This track couldn't be loaded.";
  if (!state.ready || state.buffering) return "Loading…";
  if (state.finished) return "Finished";
  return state.playing ? "Playing" : "Paused";
}

function problemText(state: AudioState): string | null {
  switch (state.problem) {
    case "blocked":
      return "The browser didn't let playback start by itself. Press Play to start listening; nothing was saved.";
    case "failed":
      return "Playback couldn't start. Check your connection, then press Play again.";
    case "load":
      return "This track couldn't be loaded. Check your connection or sign in again, then choose the track again.";
    case null:
      return null;
  }
}

function rateLabel(rate: number): string {
  return `${Number.isInteger(rate * 10) ? rate.toFixed(1) : rate.toFixed(2)}×`;
}

function countdown(seconds: number): string {
  return clockTime(Math.max(0, seconds));
}

function trackName(filename: string | undefined): string {
  return (filename ?? "").replace(/\.[A-Za-z0-9]{2,5}$/, "");
}

type Scrub = { track: number; segment: Segment; value: number };

function heldAt(tracks: ReaderPublication["assets"], state: AudioState, value: number): Scrub {
  return { track: state.track, segment: segmentAt(trackChapters(tracks[state.track], state.duration), state.position, state.duration), value };
}

function volumeAdjustable(): boolean {
  try {
    const probe = document.createElement("audio");
    probe.volume = 0.5;
    return probe.volume === 0.5;
  } catch {
    return false;
  }
}

function PlayerControls({ session, publication, clock }: { session: AudioSession; publication: ReaderPublication; clock: SleepClock }) {
  const state = useSyncExternalStore(session.subscribe, session.getState, session.getState);
  const seekId = useId();
  const sideId = useId();
  const seek = useRef<HTMLInputElement>(null);
  const [scrub, setScrub] = useState<Scrub | null>(null);
  const [sideOpen, setSideOpen] = useState(false);
  const sideToggle = useRef<HTMLButtonElement>(null);
  const sideClose = useRef<HTMLButtonElement>(null);
  const [adjustable] = useState(volumeAdjustable);
  const scrubbing = useRef<Scrub | null>(null);
  const [timer] = useState(
    () =>
      new SleepTimer(clock, () => {
        session.settle();
        session.pause();
      }),
  );
  const sleep = useSyncExternalStore(timer.subscribe, timer.getState, timer.getState);
  const tracks = publication.assets;
  const multiTrack = tracks.length > 1;
  const chapters = useMemo(() => trackChapters(tracks[state.track], state.duration), [tracks, state.track, state.duration]);
  const live = segmentAt(chapters, state.position, state.duration);
  const held = scrub && scrub.track === state.track ? scrub : null;
  const segment = held?.segment ?? live;
  const length = Math.max(segment.end - segment.start, 0);
  const offset = held?.value ?? Math.min(Math.max(state.position - segment.start, 0), length);
  const chapter = segment.chapter === null ? undefined : chapters[segment.chapter];

  useEffect(() => () => timer.destroy(), [timer]);

  useEffect(() => {
    if (!sideOpen) return;
    sideClose.current?.focus();
    const escape = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      setSideOpen(false);
      sideToggle.current?.focus();
    };
    document.addEventListener("keydown", escape);
    return () => document.removeEventListener("keydown", escape);
  }, [sideOpen]);

  useEffect(
    () =>
      session.subscribe(() => timer.observe(session.getState())),
    [session, timer],
  );

  useEffect(() => {
    const element = seek.current;
    if (!element) return;
    const commit = () => {
      const target = scrubbing.current ?? heldAt(tracks, session.getState(), Number(element.value));
      scrubbing.current = null;
      setScrub(null);
      if (target.track !== session.getState().track) return;
      const offset = Math.min(Math.max(Number(element.value), 0), target.segment.end - target.segment.start);
      session.seek(target.segment.start + offset);
    };
    element.addEventListener("change", commit);
    return () => element.removeEventListener("change", commit);
  }, [session, tracks]);

  const drag = (value: number) => {
    if (scrubbing.current && scrubbing.current.track !== state.track) return;
    const next = scrubbing.current ? { ...scrubbing.current, value } : heldAt(tracks, state, value);
    scrubbing.current = next;
    setScrub(next);
  };

  const problem = problemText(state);
  const bookLeft = bookRemaining(tracks, state.track, state.position, state.duration);
  const showOverall = bookLeft !== null && (multiTrack || chapter !== undefined);
  const chapterIndex = live.chapter;
  const nextChapter = chapterIndex !== null ? chapters[chapterIndex + 1] : chapters.find((candidate) => candidate.start > state.position);
  const hasNext = nextChapter !== undefined || state.track + 1 < tracks.length;
  const steps = chapters.length > 0 || multiTrack;
  const stepNoun = chapters.length > 0 ? "chapter" : "track";
  const loading = (!state.ready && state.problem === null) || (state.buffering && state.playing);

  const previous = () => {
    const current = session.getState();
    const start = chapterIndex !== null ? live.start : 0;
    if (current.position - start > RESTART_WINDOW) {
      session.seek(start);
      return;
    }
    const before = chapterIndex !== null && chapterIndex > 0 ? chapters[chapterIndex - 1] : undefined;
    if (before) session.seek(before.start);
    else if (current.track > 0) session.chooseTrack(current.track - 1);
    else session.seek(0);
  };

  const next = () => {
    if (nextChapter) session.seek(nextChapter.start);
    else if (state.track + 1 < tracks.length) session.chooseTrack(state.track + 1);
  };

  const closeSide = () => {
    if (!sideOpen) return;
    setSideOpen(false);
    sideToggle.current?.focus();
  };

  const fill = length > 0 ? Math.min(100, (offset / length) * 100) : 0;
  const side = chapters.length > 0 ? "chapters" : multiTrack ? "tracks" : null;
  const sideHeading = side === "chapters" ? (multiTrack ? "Chapters in this track" : "Chapters") : "Tracks";

  return (
    <div className="player-stage" data-side={side ?? undefined}>
      <div className="player-deck">
        <PlayerHeading publication={publication}>
          {chapter && segment.chapter !== null ? <p className="player-chapter">{chapter.title ?? `Chapter ${segment.chapter + 1} of ${chapters.length}`}</p> : null}
          {multiTrack ? (
            <p className="player-track">
              <span className="player-track-badge">{`Track ${state.track + 1} of ${tracks.length}`}</span>
              {chapter ? null : <span className="player-track-name">{trackName(tracks[state.track]?.filename)}</span>}
            </p>
          ) : null}
          {state.finished || state.problem === "load" ? <p className="player-badge">{stateLabel(state)}</p> : null}
        </PlayerHeading>

        <div className="player-seek">
          <label htmlFor={seekId} className="sr-only">
            {chapter ? "Position in this chapter" : "Position in this track"}
          </label>
          <input
            ref={seek}
            id={seekId}
            className="player-scrubber"
            type="range"
            min={0}
            max={length}
            step={1}
            value={offset}
            disabled={!state.ready}
            style={{ "--fill": `${fill}%` } as CSSProperties}
            aria-valuetext={chapter ? `${clockTime(offset)} of ${clockTime(length)}, ${clockTime(length - offset)} left in this chapter` : `${clockTime(offset)} of ${clockTime(length)}`}
            onChange={(event) => drag(Number(event.currentTarget.value))}
          />
          <p className="player-times">
            <span>{clockTime(offset)}</span>
            <span>{state.ready ? `-${clockTime(length - offset)}` : "—"}</span>
          </p>
          {showOverall && bookLeft !== null ? (
            <p className="player-overall">
              <span>{`${clockTime(bookLeft)} left in the book`}</span>
            </p>
          ) : null}
        </div>

        <div className="player-transport" role="group" aria-label="Playback">
          {steps ? (
            <button type="button" className="player-step" aria-label={`Previous ${stepNoun}`} title={`Previous ${stepNoun}`} disabled={!state.ready} onClick={previous}>
              <PreviousIcon />
            </button>
          ) : (
            <span className="player-step-spacer" aria-hidden="true" />
          )}
          <button type="button" className="player-skip" aria-label="Back 15 s" title="Back 15 seconds" disabled={!state.ready} onClick={() => session.skipBack()}>
            <SkipIcon direction="back" seconds={15} />
          </button>
          <button
            type="button"
            className="player-play"
            aria-label={state.playing ? "Pause" : "Play"}
            title={state.playing ? "Pause" : "Play"}
            aria-busy={loading || undefined}
            disabled={!state.ready && state.problem !== "load" && state.problem !== "failed"}
            onClick={() => session.toggle()}
          >
            {state.playing ? <PauseIcon /> : <PlayIcon />}
            {loading ? <span className="player-play-spinner" aria-hidden="true" /> : null}
          </button>
          <button type="button" className="player-skip" aria-label="Forward 30 s" title="Forward 30 seconds" disabled={!state.ready} onClick={() => session.skipForward()}>
            <SkipIcon direction="forward" seconds={30} />
          </button>
          {steps ? (
            <button type="button" className="player-step" aria-label={`Next ${stepNoun}`} title={`Next ${stepNoun}`} disabled={!state.ready || !hasNext} onClick={next}>
              <NextIcon />
            </button>
          ) : (
            <span className="player-step-spacer" aria-hidden="true" />
          )}
        </div>

        <div className="player-secondary" role="group" aria-label="Listening options">
          <Popover label={`Playback speed, ${rateLabel(state.rate)}`} title={`Speed, ${rateLabel(state.rate)}`} align="center" placement="above" active={state.rate !== 1} trigger={<><GaugeIcon /><span className="reader-pill-text">{rateLabel(state.rate)}</span></>} panelLabel="Playback speed">
            {(close) => (
              <div className="choice-grid">
                {PLAYBACK_RATES.map((rate) => (
                  <button
                    key={rate}
                    type="button"
                    className="choice"
                    aria-pressed={state.rate === rate}
                    onClick={() => {
                      session.setRate(rate);
                      close();
                    }}
                  >
                    {rateLabel(rate)}
                  </button>
                ))}
              </div>
            )}
          </Popover>
          <SleepControl timer={timer} sleep={sleep} chapterEnd={live.end} track={state.track} hasChapters={chapters.length > 0} ready={state.ready} />
          {adjustable ? <VolumeControl session={session} volume={state.volume} muted={state.muted} /> : null}
          <Popover label="Go to a time" align="center" placement="above" trigger={<><ClockIcon /><span className="reader-pill-text">Go to</span></>} panelClassName="player-goto-panel">
            {(close) => <GoToTime key={state.track} session={session} ready={state.ready} segment={live} onDone={close} />}
          </Popover>
          {multiTrack && side === "chapters" ? (
            <Popover label={`Tracks, track ${state.track + 1} of ${tracks.length}`} align="center" placement="above" trigger={<><ListIcon /><span className="reader-pill-text">Tracks</span></>} panelClassName="player-tracks-panel" panelLabel="Tracks">
              {(close) => (
                <TrackList
                  tracks={tracks}
                  current={state.track}
                  onChoose={(index) => {
                    session.chooseTrack(index);
                    close();
                  }}
                />
              )}
            </Popover>
          ) : null}
          {side ? (
            <button ref={sideToggle} type="button" className="reader-pill player-side-toggle" aria-expanded={sideOpen} aria-controls={sideId} onClick={() => setSideOpen((open) => !open)}>
              <ListIcon />
              <span className="reader-pill-text">{side === "chapters" ? "Chapters" : "Tracks"}</span>
            </button>
          ) : null}
        </div>

        <p className="sr-only" role="status">
          {stateLabel(state)}
        </p>
        {problem ? (
          <p className="form-error reader-error player-problem" role="alert">
            {problem}
          </p>
        ) : null}
        <StatusHost className="player-status" />
      </div>

      {side ? (
        <aside id={sideId} className="player-side" data-open={sideOpen ? "true" : undefined} aria-labelledby={`${sideId}-heading`}>
          <div className="player-side-header">
            <h2 id={`${sideId}-heading`}>{side === "chapters" ? `${sideHeading} (${chapters.length})` : `${sideHeading} (${tracks.length})`}</h2>
            <button ref={sideClose} type="button" className="reader-icon-button player-side-close" aria-label={`Close ${side}`} onClick={closeSide}>
              <CloseIcon />
            </button>
          </div>
          {side === "chapters" ? (
            <ChapterList
              chapters={chapters}
              current={live.chapter}
              label={sideHeading}
              playing={state.playing}
              ready={state.ready}
              onChoose={(start) => {
                session.seek(start);
                closeSide();
              }}
            />
          ) : (
            <TrackList
              tracks={tracks}
              current={state.track}
              playing={state.playing}
              onChoose={(index) => {
                session.chooseTrack(index);
                closeSide();
              }}
            />
          )}
        </aside>
      ) : null}
    </div>
  );
}

function SleepControl({ timer, sleep, chapterEnd, track, hasChapters, ready }: { timer: SleepTimer; sleep: SleepState; chapterEnd: number; track: number; hasChapters: boolean; ready: boolean }) {
  const endLabel = hasChapters ? "End of chapter" : "End of track";
  const shown = sleep.kind === "minutes" ? countdown(sleep.remaining) : sleep.kind === "chapter" ? (hasChapters ? "Chapter end" : "Track end") : "Sleep";
  const name = sleep.kind === "minutes" ? `Sleep timer, ${countdown(sleep.remaining)} left` : sleep.kind === "chapter" ? `Sleep timer, until the ${hasChapters ? "chapter" : "track"} ends` : "Sleep timer, off";
  return (
    <Popover label={name} align="center" placement="above" active={sleep.kind !== "off"} triggerClassName="player-sleep" trigger={<><MoonIcon /><span className="reader-pill-text player-sleep-time">{shown}</span></>} panelLabel="Sleep timer">
      {(close) => (
        <div className="choice-grid choice-grid--wide">
          <button
            type="button"
            className="choice"
            aria-pressed={sleep.kind === "off"}
            onClick={() => {
              timer.cancel();
              close();
            }}
          >
            Off
          </button>
          {SLEEP_MINUTES.map((minutes) => (
            <button
              key={minutes}
              type="button"
              className="choice"
              aria-pressed={sleep.kind === "minutes" && sleep.minutes === minutes}
              onClick={() => {
                timer.forMinutes(minutes);
                close();
              }}
            >
              {`${minutes} min`}
            </button>
          ))}
          <button
            type="button"
            className="choice choice--span"
            aria-pressed={sleep.kind === "chapter"}
            disabled={!ready}
            onClick={() => {
              timer.untilChapterEnds(track, chapterEnd);
              close();
            }}
          >
            {endLabel}
          </button>
        </div>
      )}
    </Popover>
  );
}

function VolumeControl({ session, volume, muted }: { session: AudioSession; volume: number; muted: boolean }) {
  const level = muted ? 0 : Math.round(volume * 100);
  return (
    <div className="player-volume" role="group" aria-label="Volume">
      <button type="button" className="reader-pill player-mute" aria-label={muted ? "Unmute" : "Mute"} aria-pressed={muted} title={muted ? "Unmute" : "Mute"} onClick={() => session.toggleMute()}>
        <VolumeIcon muted={muted || volume === 0} />
      </button>
      <input
        className="player-volume-slider"
        type="range"
        min={0}
        max={100}
        step={5}
        value={level}
        aria-label="Volume"
        aria-valuetext={`${level}%`}
        style={{ "--fill": `${level}%` } as CSSProperties}
        onChange={(event) => session.setVolume(Number(event.currentTarget.value) / 100)}
      />
    </div>
  );
}

function GoToTime({ session, ready, segment, onDone }: { session: AudioSession; ready: boolean; segment: Segment; onDone: () => void }) {
  const inputId = useId();
  const hintId = useId();
  const errorId = useId();
  const field = useRef<HTMLInputElement>(null);
  const [text, setText] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [frozen, setFrozen] = useState<Segment | null>(null);
  const target = frozen ?? segment;
  const duration = target.end - target.start;
  const scope = target.chapter === null ? "track" : "chapter";

  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (!ready) return;
    const seconds = parseClock(text);
    if (seconds === null || seconds > duration) {
      setError(seconds === null ? "Enter a time like 12:34 or 1:02:03." : `That is past the end of this ${scope}, which is ${clockTime(duration)} long.`);
      field.current?.focus();
      return;
    }
    setError(null);
    setText("");
    setFrozen(null);
    session.seek(target.start + seconds);
    onDone();
  };

  return (
    <form
      className="player-goto"
      noValidate
      onSubmit={submit}
      onBlur={(event) => {
        if (!event.currentTarget.contains(event.relatedTarget) && text === "") setFrozen(null);
      }}
    >
      <label htmlFor={inputId}>{`Go to a time in this ${scope}`}</label>
      <div className="player-goto-row">
        <input
          ref={field}
          id={inputId}
          type="text"
          autoComplete="off"
          spellCheck={false}
          placeholder="0:00"
          value={text}
          disabled={!ready}
          aria-invalid={error !== null}
          aria-describedby={error === null ? hintId : `${hintId} ${errorId}`}
          onFocus={() => setFrozen((held) => held ?? segment)}
          onChange={(event) => {
            setFrozen((held) => held ?? segment);
            setText(event.currentTarget.value);
            setError(null);
          }}
        />
        <button type="submit" className="button button--primary" disabled={!ready}>
          Go
        </button>
      </div>
      <p id={hintId} className="field-hint">
        Minutes and seconds (M:SS) or hours, minutes and seconds (H:MM:SS).
      </p>
      <p id={errorId} className="field-error" aria-live="polite">
        {error}
      </p>
    </form>
  );
}

function Playing({ playing }: { playing: boolean }) {
  return (
    <span className={`playing-bars${playing ? " playing-bars--live" : ""}`} aria-hidden="true">
      <span />
      <span />
      <span />
    </span>
  );
}

function ChapterList({ chapters, current, label, playing, ready, onChoose }: { chapters: Chapter[]; current: number | null; label: string; playing: boolean; ready: boolean; onChoose: (start: number) => void }) {
  const active = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    active.current?.scrollIntoView?.({ block: "nearest" });
  }, [current]);
  return (
    <ol className="player-chapter-list" aria-label={label}>
      {chapters.map((chapter, index) => {
        const name = chapterName(chapter, index);
        const length = clockTime(chapter.end - chapter.start);
        const isCurrent = index === current;
        return (
          <li key={`${index}-${chapter.start}`}>
            <button ref={isCurrent ? active : undefined} type="button" className="player-chapter-choice" disabled={!ready} aria-label={`${name}, ${length}`} aria-current={isCurrent ? "true" : undefined} onClick={() => onChoose(chapter.start)}>
              <span className="player-chapter-index" aria-hidden="true">
                {isCurrent ? <Playing playing={playing} /> : index + 1}
              </span>
              <span className="player-chapter-name">{name}</span>
              <span className="player-chapter-length">{length}</span>
            </button>
          </li>
        );
      })}
    </ol>
  );
}

function TrackList({ tracks, current, playing = false, onChoose }: { tracks: ReaderPublication["assets"]; current: number; playing?: boolean; onChoose: (index: number) => void }) {
  return (
    <ol className="player-chapter-list" aria-label="Tracks">
      {tracks.map((track, index) => {
        const isCurrent = index === current;
        const length = track.audio_timeline?.duration_seconds;
        return (
          <li key={track.id}>
            <button type="button" className="player-chapter-choice" aria-current={isCurrent ? "true" : undefined} onClick={() => onChoose(index)}>
              <span className="player-chapter-index" aria-hidden="true">
                {isCurrent ? <Playing playing={playing} /> : index + 1}
              </span>
              <span className="player-chapter-name">{trackName(track.filename) || `Track ${index + 1}`}</span>
              {typeof length === "number" ? <span className="player-chapter-length">{clockTime(length)}</span> : null}
            </button>
          </li>
        );
      })}
    </ol>
  );
}
