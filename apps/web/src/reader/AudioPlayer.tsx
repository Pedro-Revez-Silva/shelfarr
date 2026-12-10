import { useEffect, useId, useMemo, useRef, useState, useSyncExternalStore, type FormEvent } from "react";
import type { ProgressPlace, ReaderPublication, StoredProgress } from "../contract";
import { useServices } from "../services";
import { AudioSession, PLAYBACK_RATES, type AudioState } from "./audio";
import { bookRemaining, chapterName, parseClock, segmentAt, trackChapters, type Chapter, type Segment } from "./chapters";
import { playKey } from "./keys";
import { clockTime } from "./progress";

type Props = {
  publication: ReaderPublication;
  record: (place: ProgressPlace) => void;
  flush: () => void;
  registerPlace: (show: ((progress: StoredProgress) => void) | null) => void;
  registerLeave: (leave: (() => void) | null) => void;
  registerSettle?: (settle: (() => void) | null) => void;
};

export function AudioPlayer({ publication, record, flush, registerPlace, registerLeave, registerSettle }: Props) {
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
      if (!playKey(event)) return;
      event.preventDefault();
      session.toggle();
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
      {session ? <PlayerControls session={session} publication={publication} /> : null}
    </section>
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

type Scrub = { track: number; segment: Segment; value: number };

function heldAt(tracks: ReaderPublication["assets"], state: AudioState, value: number): Scrub {
  return { track: state.track, segment: segmentAt(trackChapters(tracks[state.track], state.duration), state.position, state.duration), value };
}

function PlayerControls({ session, publication }: { session: AudioSession; publication: ReaderPublication }) {
  const state = useSyncExternalStore(session.subscribe, session.getState, session.getState);
  const seekId = useId();
  const trackId = useId();
  const speedId = useId();
  const seek = useRef<HTMLInputElement>(null);
  const [scrub, setScrub] = useState<Scrub | null>(null);
  const scrubbing = useRef<Scrub | null>(null);
  const tracks = publication.assets;
  const duration = Number.isFinite(state.duration) ? state.duration : 0;
  const chapters = useMemo(() => trackChapters(tracks[state.track], state.duration), [tracks, state.track, state.duration]);
  const live = segmentAt(chapters, state.position, state.duration);
  const held = scrub && scrub.track === state.track ? scrub : null;
  const segment = held?.segment ?? live;
  const length = Math.max(segment.end - segment.start, 0);
  const offset = held?.value ?? Math.min(Math.max(state.position - segment.start, 0), length);
  const chapter = segment.chapter === null ? undefined : chapters[segment.chapter];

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
  return (
    <>
      <p className="player-track">
        Track {state.track + 1} of {tracks.length}: <span className="player-track-name">{tracks[state.track]?.filename}</span>
      </p>
      {chapter && segment.chapter !== null ? (
        <p className="player-chapter">
          {chapter.title ?? `Chapter ${segment.chapter + 1} of ${chapters.length}`}
        </p>
      ) : null}
      <div className="player-seek">
        <label htmlFor={seekId}>{chapter ? "Position in this chapter" : "Position in this track"}</label>
        <input
          ref={seek}
          id={seekId}
          type="range"
          min={0}
          max={length}
          step={1}
          value={offset}
          disabled={!state.ready}
          aria-valuetext={chapter ? `${clockTime(offset)} of ${clockTime(length)}, ${clockTime(length - offset)} left in this chapter` : `${clockTime(offset)} of ${clockTime(length)}`}
          onChange={(event) => drag(Number(event.currentTarget.value))}
        />
        <p className="player-times">
          <span>{clockTime(offset)}</span>
          {chapter ? <span>{`${clockTime(length - offset)} left`}</span> : <span>{state.ready ? clockTime(duration) : "—"}</span>}
        </p>
        {chapter || bookLeft !== null ? (
          <p className="player-overall">
            {chapter ? <span>{`${clockTime(state.position)} of ${state.ready ? clockTime(duration) : "—"} in this track`}</span> : null}
            {bookLeft !== null ? <span>{`${clockTime(bookLeft)} left in the book`}</span> : null}
          </p>
        ) : null}
      </div>
      <div className="player-buttons">
        <button type="button" className="button" disabled={!state.ready} onClick={() => session.skipBack()}>
          Back 15 s
        </button>
        <button type="button" className="button button--primary button--large player-play" disabled={!state.ready && state.problem !== "load" && state.problem !== "failed"} onClick={() => session.toggle()}>
          {state.playing ? "Pause" : "Play"}
        </button>
        <button type="button" className="button" disabled={!state.ready} onClick={() => session.skipForward()}>
          Forward 30 s
        </button>
      </div>
      <div className="player-options">
        <label className="reader-field" htmlFor={trackId}>
          <span>Track</span>
          <select id={trackId} value={state.track} onChange={(event) => session.chooseTrack(Number(event.currentTarget.value))}>
            {tracks.map((track, index) => (
              <option key={track.id} value={index}>
                {`${index + 1}. ${track.filename}`}
              </option>
            ))}
          </select>
        </label>
        <div className="player-track-buttons">
          <button type="button" className="button" disabled={state.track === 0} onClick={() => session.chooseTrack(state.track - 1)}>
            Previous track
          </button>
          <button type="button" className="button" disabled={state.track + 1 >= tracks.length} onClick={() => session.chooseTrack(state.track + 1)}>
            Next track
          </button>
        </div>
        <label className="reader-field" htmlFor={speedId}>
          <span>Speed</span>
          <select id={speedId} value={String(state.rate)} onChange={(event) => session.setRate(Number(event.currentTarget.value))}>
            {PLAYBACK_RATES.map((rate) => (
              <option key={rate} value={String(rate)}>
                {`${rate}×`}
              </option>
            ))}
          </select>
        </label>
      </div>
      <GoToTime key={state.track} session={session} ready={state.ready} segment={live} />
      {chapters.length > 0 ? (
        <ChapterList chapters={chapters} current={live.chapter} heading={tracks.length > 1 ? "Chapters in this track" : "Chapters"} ready={state.ready} onChoose={(start) => session.seek(start)} />
      ) : null}
      <p className="player-state">{stateLabel(state)}</p>
      {problem ? (
        <p className="form-error reader-error" role="alert">
          {problem}
        </p>
      ) : null}
    </>
  );
}

function GoToTime({ session, ready, segment }: { session: AudioSession; ready: boolean; segment: Segment }) {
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
  };

  return (
    <form className="player-goto" noValidate onSubmit={submit} onBlur={(event) => {
      if (!event.currentTarget.contains(event.relatedTarget) && text === "") setFrozen(null);
    }}>
      <label htmlFor={inputId}>{`Go to a time in this ${scope}`}</label>
      <p id={hintId} className="field-hint">
        Minutes and seconds (M:SS) or hours, minutes and seconds (H:MM:SS).
      </p>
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
        <button type="submit" className="button" disabled={!ready}>
          Go
        </button>
      </div>
      <p id={errorId} className="field-error" aria-live="polite">
        {error}
      </p>
    </form>
  );
}

function ChapterList({ chapters, current, heading, ready, onChoose }: { chapters: Chapter[]; current: number | null; heading: string; ready: boolean; onChoose: (start: number) => void }) {
  return (
    <details className="player-chapters">
      <summary>{`${heading} (${chapters.length})`}</summary>
      <ol className="player-chapter-list">
        {chapters.map((chapter, index) => {
          const name = chapterName(chapter, index);
          const length = clockTime(chapter.end - chapter.start);
          return (
            <li key={`${index}-${chapter.start}`}>
              <button type="button" className="player-chapter-choice" disabled={!ready} aria-label={`${name}, ${length}`} aria-current={index === current ? "true" : undefined} onClick={() => onChoose(chapter.start)}>
                <span className="player-chapter-name">{name}</span>
                <span className="player-chapter-length">{length}</span>
              </button>
            </li>
          );
        })}
      </ol>
    </details>
  );
}
