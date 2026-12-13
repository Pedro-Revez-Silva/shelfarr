import { useCallback, useEffect, useId, useRef, useState } from "react";
import { CheckIcon, DownloadIcon } from "../reader/icons";
import { Popover } from "../reader/Popover";
import { downloads, type DownloadRecord, type DownloadState } from "./classic";
import { transferFraction, transferShown } from "./transfer";

type Props = {
  base: string;
  account: string;
  id: string;
  publication: unknown;
  supported: boolean;
  listening: boolean;
  downloadsHref: string;
  maxAgeDays: number;
  current: () => boolean;
};

type View = { record: DownloadRecord | null; state: DownloadState; received: number };

const CONFIRM_MS = 6000;

function percent(done: number, total: number): number {
  return total ? Math.floor((done / total) * 100) : 0;
}

function describe(view: View, older: boolean, size: string, listening: boolean): string {
  const { state } = view;
  switch (state.kind) {
    case "none":
      return `${listening ? "Listen" : "Read"} without a connection · ${size}`;
    case "downloading": {
      const done = Math.min(state.total, state.done + view.received);
      return `${state.update ? "Updating" : "Downloading"} · ${percent(done, state.total)}% of ${downloads.formatBytes(state.total)}`;
    }
    case "paused":
      return `Download paused at ${percent(state.done, state.total)}%`;
    case "failed":
      return "Download stopped";
    case "ready":
      return older ? "Available offline · an older edition" : `Available offline · ${size}`;
  }
}

function badge(view: View, older: boolean): string {
  const { state } = view;
  switch (state.kind) {
    case "none":
      return "Download";
    case "downloading":
      return `${percent(Math.min(state.total, state.done + view.received), state.total)}%`;
    case "paused":
      return "Paused";
    case "failed":
      return "Stopped";
    case "ready":
      return older ? "Update" : "Offline";
  }
}

function noteOf(view: View, older: boolean): string | null {
  const { state } = view;
  if (state.kind === "downloading" && state.update) return "The current download stays available until the update finishes.";
  if (state.kind === "paused" || state.kind === "failed") {
    const message = state.error?.message ?? null;
    return state.update ? `${message ?? ""} The previous download is still available.`.trim() : message;
  }
  if (state.kind === "ready" && older) return "The server has a newer file. Update to keep the new edition offline.";
  return null;
}

export function DownloadControl({ base, account, id, publication, supported, listening, downloadsHref, maxAgeDays, current }: Props) {
  const heading = useId();
  const [view, setView] = useState<View | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [note, setNote] = useState<string | null>(null);
  const [dismissedNote, setDismissedNote] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [confirming, setConfirming] = useState(false);
  const confirmTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const check = downloads.support();
  const deployment = downloads.deploymentOf(base);
  const key = downloads.recordKey(downloads.scopeOf(deployment, account), id);
  const active = useRef(true);
  const latest = useRef(publication);
  latest.current = publication;

  const refresh = useCallback(
    async (verify = false) => {
      try {
        let record = (await downloads.getRecord(key)) ?? null;
        if (verify && record?.publication && !record.pending && !(await downloads.verify(record))) record = await downloads.markEvicted(record);
        const running = await downloads.isRunning(key);
        if (active.current) setView({ record, state: downloads.stateOf(record, running), received: 0 });
      } catch {
        if (active.current) setProblem(downloads.MESSAGES["storage"] ?? "This browser couldn't store the download.");
      }
    },
    [key],
  );

  const [watching, setWatching] = useState(false);

  useEffect(() => {
    active.current = true;
    if (!check.ok || !supported) return;
    void (async () => {
      if (await downloads.hasWorker(base)) {
        if (active.current) setWatching(true);
        await refresh(true);
      } else if (active.current) setView({ record: null, state: { kind: "none" }, received: 0 });
    })();
    return () => {
      active.current = false;
      if (confirmTimer.current) clearTimeout(confirmTimer.current);
    };
  }, [base, refresh, supported, check.ok]);

  useEffect(() => {
    if (!watching) return;
    return downloads.subscribe(deployment, (type, detail) => {
      if (detail?.key && detail.key !== key) return;
      if (type === "change") return void refresh();
      const received = detail?.received;
      if (typeof received === "number") setView((current) => (current ? { ...current, received } : current));
    });
  }, [watching, deployment, key, refresh]);

  if (!check.ok) {
    return <Frame heading={heading} text={check.reason === "insecure" ? "Offline downloads need a secure (HTTPS) connection to this server." : (downloads.MESSAGES["unsupported"] ?? "")} state="unavailable" />;
  }
  if (!supported) return <Frame heading={heading} text="This book can't be kept offline in the web reader." state="unavailable" />;
  if (problem) return <Frame heading={heading} text={problem} state="unavailable" />;
  if (!view) return <Frame heading={heading} text="Checking this device…" state="checking" />;

  const record = view.record;
  const state = view.state;
  const older = state.kind === "ready" && record?.publication !== null && record?.publication !== undefined && downloads.editionOf(record.publication) !== downloads.editionOf(publication);
  const size = downloads.formatBytes(downloads.bytesOf(state.kind === "none" ? publication : (record?.pending ?? record?.publication)));
  const primary = state.kind === "none" ? "Download" : state.kind === "paused" ? "Resume" : state.kind === "failed" ? "Try again" : older ? "Update" : null;
  const secondary = state.kind === "ready" ? (confirming ? "Remove from this device?" : "Remove") : state.kind === "none" ? null : "Cancel";
  const shownNote = confirming ? "Select again to remove the download. Your saved place is kept." : (note ?? noteOf(view, older));
  const progress = transferShown(state);
  const fraction = transferFraction(state, view.received);

  const start = async () => {
    setBusy(true);
    setNote(null);
    setDismissedNote(null);
    const persistence = downloads.requestPersistence();
    try {
      if (!(await downloads.confirmAccount({ base, account, maxAgeDays, current }))) {
        setNote(downloads.MESSAGES["account"] ?? null);
        return;
      }
      setWatching(true);
      await downloads.download(publication);
      const { progress, reading_status: status } = latest.current as { progress?: unknown; reading_status?: string | null };
      if (progress) await downloads.rememberProgress(key, progress, status ?? null);
      setNote(downloads.persistenceNote(await persistence));
      await refresh();
    } catch (error) {
      await refresh();
      setNote(error instanceof Error && error.message ? error.message : (downloads.MESSAGES["storage"] ?? null));
    } finally {
      setBusy(false);
    }
  };

  const stop = async () => {
    if (state.kind === "ready" && !confirming) {
      setConfirming(true);
      if (confirmTimer.current) clearTimeout(confirmTimer.current);
      confirmTimer.current = setTimeout(() => setConfirming(false), CONFIRM_MS);
      return;
    }
    setConfirming(false);
    if (confirmTimer.current) clearTimeout(confirmTimer.current);
    setBusy(true);
    try {
      if (state.kind === "ready") await downloads.remove(key);
      else await downloads.cancel(key);
      setNote(null);
    } catch {
      setNote("The download couldn't be removed. Try again.");
    } finally {
      setBusy(false);
      await refresh();
    }
  };

  const description = describe(view, older, size, listening);
  const status = (
    <p className="sr-only" role="status" aria-live="polite">
      {description}
    </p>
  );

  if (state.kind === "none") {
    return (
      <section className="read-download" aria-labelledby={heading} data-offline-state="none">
        <h2 id={heading} className="sr-only">
          Offline reading
        </h2>
        {status}
        <div className="read-download-start" title={description}>
          <button type="button" className="reader-pill reader-pill--accent" disabled={busy} onClick={() => void start()}>
            <DownloadIcon />
            Download
          </button>
          <span className="read-download-size" aria-hidden="true">
            {size}
          </span>
        </div>
        {shownNote && shownNote !== dismissedNote ? (
          <div className="read-download-note" role="alert">
            <p>{shownNote}</p>
            <button type="button" className="button button--subtle" onClick={() => setDismissedNote(shownNote)}>
              Dismiss
            </button>
          </div>
        ) : null}
      </section>
    );
  }

  return (
    <section className="read-download" aria-labelledby={heading} data-offline-state={older ? "update" : state.kind}>
      <h2 id={heading} className="sr-only">
        Offline reading
      </h2>
      {status}
      <Popover
        label="Download options"
        title={description}
        active={state.kind === "ready" && !older}
        className={shownNote ? "read-download-noted" : undefined}
        triggerClassName={`read-download-trigger read-download-trigger--${older ? "update" : state.kind}`}
        trigger={
          <>
            {state.kind === "ready" && !older ? <CheckIcon /> : <DownloadIcon />}
            <span className="reader-pill-text">{badge(view, older)}</span>
          </>
        }
        panelClassName="read-download-panel"
        panelLabel="Offline reading"
      >
        <p className="read-download-summary" aria-hidden="true">
          {state.kind === "ready" ? (older ? "An older edition is kept on this device" : `Kept on this device · ${size}`) : "Offline copy"}
        </p>
        {progress ? <progress className="offline-copy-progress" max={1} value={fraction} aria-label="Download progress" /> : null}
        {shownNote ? <p className="offline-copy-bytes">{shownNote}</p> : null}
        <div className="offline-copy-actions">
          {primary ? (
            <button type="button" className="button button--primary" disabled={busy} onClick={() => void start()}>
              {primary}
            </button>
          ) : null}
          {secondary ? (
            <button type="button" className={confirming ? "button button--danger" : "button button--subtle"} disabled={busy} onClick={() => void stop()}>
              {secondary}
            </button>
          ) : null}
          <a className="button button--subtle" href={downloadsHref}>
            Manage downloads
          </a>
        </div>
      </Popover>
    </section>
  );
}

function Frame({ heading, text, state }: { heading: string; text: string; state: string }) {
  return (
    <section className="read-download" aria-labelledby={heading} data-offline-state={state}>
      <h2 id={heading} className="sr-only">
        Offline reading
      </h2>
      <p className="read-download-unavailable" role="status" title={text}>
        <DownloadIcon />
        <span className="read-download-unavailable-text">{text}</span>
      </p>
    </section>
  );
}
