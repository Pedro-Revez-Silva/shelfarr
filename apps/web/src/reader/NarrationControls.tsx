import { useId, useSyncExternalStore } from "react";
import { NARRATION_RATES, type NarrationSession, type NarrationState } from "./narration";

function playLabel(state: NarrationState): string {
  if (state.state === "playing") return "Pause";
  return state.state === "finished" ? "Play again" : "Play";
}

function playName(state: NarrationState): string {
  return state.state === "playing" ? "Pause narration" : "Play narration";
}

export function NarrationControls({ session, description, pairedTitle }: { session: NarrationSession; description: string; pairedTitle: string | null }) {
  const state = useSyncExternalStore(session.subscribe, session.getState, session.getState);
  const followId = useId();
  const speedId = useId();
  return (
    <section className="narration" aria-label="Read along">
      <div className="narration-tools">
        <button type="button" className="button button--primary narration-play" aria-label={playName(state)} onClick={() => void session.toggle()}>
          {playLabel(state)}
        </button>
        <div className="narration-skip" role="group" aria-label="Move in the narration">
          <button type="button" className="button" onClick={() => session.back()}>
            Back 15 s
          </button>
          <button type="button" className="button" onClick={() => session.forward()}>
            Forward 30 s
          </button>
        </div>
        <label className="narration-follow" htmlFor={followId}>
          <input id={followId} type="checkbox" checked={state.follow} onChange={(event) => session.setFollow(event.currentTarget.checked)} />
          Follow the text
        </label>
        <label className="reader-field" htmlFor={speedId}>
          <span>Speed</span>
          <select id={speedId} value={String(state.rate)} onChange={(event) => session.setRate(Number(event.currentTarget.value))}>
            {NARRATION_RATES.map((rate) => (
              <option key={rate} value={String(rate)}>
                {`${rate}×`}
              </option>
            ))}
          </select>
        </label>
      </div>
      <p className="narration-note">{description}</p>
      {state.offer ? (
        <div className="notice reader-notice reader-offer" role="status">
          <p>You listened further in the audiobook.</p>
          <div className="narration-offer-actions">
            <button type="button" className="button" onClick={() => void session.useOffer()}>
              Go there
            </button>
            <button type="button" className="button" onClick={() => session.dismissOffer()}>
              Not now
            </button>
          </div>
        </div>
      ) : null}
      {state.pairedConflict && pairedTitle ? (
        <p className="notice reader-notice" role="status">{`“${pairedTitle}” has a different place on another device. Open the audiobook to choose which to keep.`}</p>
      ) : null}
      {state.problem ? (
        <p className="form-error reader-error" role="alert">
          {state.problem}
        </p>
      ) : null}
    </section>
  );
}

export function NarrationPill({ session }: { session: NarrationSession }) {
  const state = useSyncExternalStore(session.subscribe, session.getState, session.getState);
  if (!state.started) return null;
  return (
    <div className="narration-pill" role="group" aria-label="Narration">
      <button type="button" className="button button--primary" aria-label={playName(state)} onClick={() => void session.toggle()}>
        {playLabel(state)}
      </button>
      {state.suspended ? (
        <button type="button" className="button" onClick={() => session.returnToNarration()}>
          Back to the narration
        </button>
      ) : null}
    </div>
  );
}
