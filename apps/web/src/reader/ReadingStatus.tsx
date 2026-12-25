import { useEffect, useId, useRef, useState } from "react";
import type { ReaderPublication } from "../contract";
import { BookmarkIcon, CheckIcon } from "./icons";

type Status = ReaderPublication["reading_status"];

const CHOICES: [Status, string][] = [
  ["unread", "Unread"],
  ["in_progress", "Reading"],
  ["finished", "Finished"],
];

export type StatusOutcome = { ok: true } | { ok: false; message: string };
export type StatusSaver = (status: Status) => Promise<StatusOutcome>;
export type StatusHandle = { drain: () => Promise<void>; unsaved: () => boolean };

type Props = { initial: Status; save: StatusSaver; register?: (handle: StatusHandle | null) => void };

type Phase = { kind: "idle" } | { kind: "saving" } | { kind: "saved" } | { kind: "failed"; message: string; status: Status; dismissed: boolean };

const SAVED = "Reading status saved. Your saved place is kept.";

export function settleStatus(handle: StatusHandle | null, ms: number): Promise<void> {
  if (!handle) return Promise.resolve();
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<void>((resolve) => {
    timer = setTimeout(resolve, ms);
  });
  return Promise.race([handle.drain(), late]).finally(() => clearTimeout(timer));
}

export function classicStatusSaver(address: string, account: string): StatusSaver {
  return (status) => saveClassic(address, account, status);
}

async function saveClassic(address: string, account: string, status: Status): Promise<StatusOutcome> {
  const token = document.querySelector<HTMLMetaElement>('meta[name="csrf-token"]')?.content ?? "";
  let response: Response;
  try {
    response = await fetch(address, {
      method: "PUT",
      credentials: "same-origin",
      redirect: "manual",
      headers: { "Content-Type": "application/json", Accept: "application/json", "X-CSRF-Token": token, "X-Shelfarr-Account": account },
      body: JSON.stringify({ status }),
    });
  } catch {
    return { ok: false, message: "The status wasn't saved. Check your connection, then try again." };
  }
  if (response.ok) return { ok: true };
  if (response.type === "opaqueredirect" || response.status === 401) return { ok: false, message: "Sign in again to save the status." };
  const body = (await response.json().catch(() => null)) as { message?: unknown } | null;
  return { ok: false, message: typeof body?.message === "string" ? body.message : "The status wasn't saved. Reload the page and try again." };
}

function announcement(phase: Phase): string {
  if (phase.kind === "saving") return "Saving the reading status…";
  if (phase.kind === "saved") return SAVED;
  return "";
}

export function ReadingStatus({ initial, save, register }: Props) {
  const field = useId();
  const [status, setStatus] = useState<Status>(initial);
  const [phase, setPhase] = useState<Phase>({ kind: "idle" });
  const wanted = useRef<Status | null>(null);
  const sending = useRef<Promise<void> | null>(null);
  const failed = useRef(false);

  useEffect(() => {
    if (!register) return;
    register({ drain: () => sending.current ?? Promise.resolve(), unsaved: () => failed.current || wanted.current !== null || sending.current !== null });
    return () => register(null);
  }, [register]);

  const send = () => {
    if (sending.current) return;
    sending.current = (async () => {
      try {
        while (wanted.current !== null) {
          const next = wanted.current;
          wanted.current = null;
          const outcome = await save(next).catch((): StatusOutcome => ({ ok: false, message: "The status wasn't saved. Try again." }));
          if (wanted.current !== null) continue;
          failed.current = !outcome.ok;
          setPhase(outcome.ok ? { kind: "saved" } : { kind: "failed", message: outcome.message, status: next, dismissed: false });
        }
      } finally {
        sending.current = null;
      }
    })();
  };

  const choose = (next: Status) => {
    setStatus(next);
    setPhase({ kind: "saving" });
    wanted.current = next;
    send();
  };

  return (
    <div className="read-status" data-state={phase.kind}>
      <label htmlFor={field} className="sr-only">
        Reading status
      </label>
      <span className="read-status-icon">
        <BookmarkIcon />
      </span>
      <select id={field} className="read-status-select" value={status} onChange={(event) => choose(event.currentTarget.value as Status)}>
        {CHOICES.map(([value, label]) => (
          <option key={value} value={value}>
            {label}
          </option>
        ))}
      </select>
      <span className="read-status-mark" aria-hidden="true">
        {phase.kind === "saving" ? <span className="spinner spinner--small" /> : phase.kind === "saved" ? <CheckIcon size={14} /> : null}
      </span>
      <span className="sr-only" role="status">
        {announcement(phase)}
      </span>
      {phase.kind === "failed" && phase.dismissed ? (
        <button type="button" className="read-status-retry" aria-label="The reading status wasn't saved. Try again" title="Not saved. Try again" onClick={() => choose(phase.status)}>
          !
        </button>
      ) : null}
      {phase.kind === "failed" && !phase.dismissed ? (
        <div className="read-status-error" role="alert">
          <p>{phase.message}</p>
          <span className="read-status-error-actions">
            <button type="button" className="button button--subtle" onClick={() => choose(phase.status)}>
              Try again
            </button>
            <button type="button" className="button button--subtle" onClick={() => setPhase({ ...phase, dismissed: true })}>
              Dismiss
            </button>
          </span>
        </div>
      ) : null}
    </div>
  );
}
