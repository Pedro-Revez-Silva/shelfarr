import { useCallback, useEffect, useRef, useState } from "react";
import { useDocumentTitle } from "../title";
import { downloads, type DownloadRecord, type DownloadState } from "./classic";
import { InstallApp } from "./InstallApp";
import { transferFraction, transferShown } from "./transfer";

type Props = {
  base: string;
  account: string;
  connected: boolean;
  publications: string;
  library: string | null;
  previewDownloads: string | null;
  notice?: string | null;
};

type Row = { record: DownloadRecord; state: DownloadState };
type Listing = { rows: Row[]; used: number; free: number | null; persisted: boolean | null; others: { count: number; bytes: number } };

const CONFIRM_MS = 6000;

function readerHref(base: string, id: string): string {
  return `${base}/read/${encodeURIComponent(id)}`;
}

function describe(state: DownloadState, received: number): string {
  if (state.kind === "none") return "";
  if (state.kind === "ready") return `Available offline · ${downloads.formatBytes(state.total)}`;
  const done = Math.min(state.total, state.done + (state.kind === "downloading" ? received : 0));
  const percent = state.total ? Math.floor((done / state.total) * 100) : 0;
  const files = state.files > 1 ? ` · ${state.filesDone} of ${state.files} files` : "";
  if (state.kind === "downloading") return `${state.update ? "Updating" : "Downloading"} · ${percent}% of ${downloads.formatBytes(state.total)}${files}`;
  if (state.kind === "paused") return `Paused at ${percent}% of ${downloads.formatBytes(state.total)}${files}`;
  return `Download stopped${files}`;
}

function noteOf(record: DownloadRecord, state: DownloadState): string {
  const notes: string[] = [];
  if ((state.kind === "paused" || state.kind === "failed") && state.error?.message) notes.push(state.error.message);
  if (state.kind !== "none" && state.kind !== "ready" && state.update) notes.push("The previous download is still available.");
  if (record.latest && state.kind === "ready") notes.push("The server has a newer edition.");
  if (record.gone) notes.push("This book is no longer in the library. The download stays here until you remove it.");
  return notes.join(" ");
}

async function listing(scope: string, deployment: string, account: string, verify: boolean): Promise<Listing> {
  let records = await downloads.listRecords(scope);
  if (verify) {
    for (const record of records) {
      if (record.publication && !record.pending && !(await downloads.verify(record))) await downloads.markEvicted(record);
    }
    records = await downloads.listRecords(scope);
  }
  const rows = await Promise.all(records.map(async (record) => ({ record, state: downloads.stateOf(record, await downloads.isRunning(record.key)) })));
  const { quota, usage, persisted } = await downloads.storageState();
  const free = quota !== null && usage !== null && Number.isFinite(quota) && Number.isFinite(usage) ? Math.max(0, quota - usage) : null;
  const others = await downloads.otherAccounts(deployment, account);
  return { rows, used: records.reduce((sum, record) => sum + downloads.storedBytes(record), 0), free, persisted, others };
}

export function ReadDownloads({ base, account, connected, publications, library, previewDownloads, notice }: Props) {
  useDocumentTitle("Downloads");
  const check = downloads.support();
  const deployment = downloads.deploymentOf(base);
  const scope = downloads.scopeOf(deployment, account);
  const [list, setList] = useState<Listing | null>(null);
  const [failed, setFailed] = useState(false);
  const [received, setReceived] = useState<Record<string, number>>({});
  const [confirming, setConfirming] = useState<string | null>(null);
  const [rowProblem, setRowProblem] = useState<Record<string, string>>({});
  const [busy, setBusy] = useState<string | null>(null);
  const timer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const latest = useRef(0);

  const render = useCallback(
    async (verify = false) => {
      const request = ++latest.current;
      try {
        const next = await listing(scope, deployment, account, verify);
        if (request === latest.current) {
          setList(next);
          setFailed(false);
        }
      } catch {
        if (request === latest.current) setFailed(true);
      }
    },
    [scope, deployment, account],
  );

  useEffect(() => {
    if (!check.ok) return;
    let current = true;
    let pending: ReturnType<typeof setTimeout> | null = null;
    const unsubscribe = downloads.subscribe(deployment, (type, detail) => {
      if (type === "progress" && detail?.key && typeof detail.received === "number") {
        const { key, received: bytes } = detail;
        setReceived((value) => ({ ...value, [key]: bytes }));
        return;
      }
      if (pending) clearTimeout(pending);
      pending = setTimeout(() => void render(), 100);
    });
    void (async () => {
      if (!(await downloads.hasWorker(base))) {
        if (current) setList({ rows: [], used: 0, free: null, persisted: null, others: { count: 0, bytes: 0 } });
        return;
      }
      await render(true);
      if (!current || !connected) return;
      try {
        await downloads.refresh(await downloads.listRecords(scope), publications, account);
        if (current) await render();
      } catch {
        return;
      }
    })();
    return () => {
      current = false;
      unsubscribe();
      if (pending) clearTimeout(pending);
    };
  }, [check.ok, base, deployment, scope, connected, publications, account, render]);

  useEffect(() => () => {
    if (timer.current) clearTimeout(timer.current);
  }, []);

  const confirm = (key: string) => {
    setConfirming(key);
    if (timer.current) clearTimeout(timer.current);
    timer.current = setTimeout(() => setConfirming(null), CONFIRM_MS);
  };

  const perform = async (name: "resume" | "update" | "cancel" | "remove" | "remove_all" | "remove_others", record: DownloadRecord | null) => {
    const target = record?.key ?? name;
    if ((name === "remove" || name === "remove_all" || name === "remove_others") && confirming !== target) return confirm(target);
    setConfirming(null);
    setBusy(target);
    try {
      if (name === "resume" && record) {
        void downloads.requestPersistence();
        await downloads.resume(record.key);
      }
      if (name === "update" && record?.latest) {
        void downloads.requestPersistence();
        await downloads.download(record.latest);
      }
      if (name === "cancel" && record) await downloads.cancel(record.key);
      if (name === "remove" && record) await downloads.remove(record.key);
      if (name === "remove_all") await downloads.removeAll(scope);
      if (name === "remove_others") await downloads.removeOtherAccounts(deployment, account);
      setRowProblem((value) => {
        const { [target]: _cleared, ...rest } = value;
        return rest;
      });
    } catch (error) {
      setRowProblem((value) => ({ ...value, [target]: error instanceof Error && error.message ? error.message : (downloads.MESSAGES["storage"] ?? "") }));
    } finally {
      setBusy(null);
      await render();
    }
  };

  const unsupported = !check.ok ? (check.reason === "insecure" ? "Offline downloads need a secure (HTTPS) connection to this server. Ask the server's administrator to enable HTTPS." : (downloads.MESSAGES["unsupported"] ?? "")) : null;

  return (
    <main id="main" className="downloads read-downloads" aria-labelledby="downloads-heading">
      <header className="downloads-header">
        {library ? (
          <a className="back-link" href={library}>
            <span aria-hidden="true">← </span>Library
          </a>
        ) : null}
        <h1 id="downloads-heading" tabIndex={-1}>
          Downloads
        </h1>
        <p className="lede">Books and audiobooks this browser keeps for reading and listening without a connection. Your places sync when you're back online.</p>
      </header>
      {notice ? (
        <p className="notice" role="status">
          {notice}
        </p>
      ) : null}
      {unsupported ? (
        <p className="notice" role="status">
          {unsupported}
        </p>
      ) : null}
      {failed ? (
        <p className="form-error" role="alert">
          {downloads.MESSAGES["storage"]}
        </p>
      ) : null}
      {check.ok && list === null && !failed ? (
        <p className="state state--loading" role="status">
          <span className="spinner" aria-hidden="true" />
          Reading this browser's downloads…
        </p>
      ) : null}
      {list && list.rows.length === 0 ? (
        <div className="state state--empty">
          <h2>Nothing downloaded yet</h2>
          <p>{connected ? "Open a book or audiobook and choose Download to keep it on this device." : "Books and audiobooks you download while online appear here, ready without a connection."}</p>
        </div>
      ) : null}
      {list && list.rows.length > 0 ? (
        <ul className="downloads-list" aria-label="Downloads on this device">
          {list.rows.map(({ record, state }) => {
            const publication = record.publication ?? record.pending;
            if (!publication) return null;
            const title = publication.title;
            const listening = publication.book_type === "audiobook";
            const removing = confirming === record.key;
            const progress = transferShown(state);
            const bytes = received[record.key] ?? 0;
            const fraction = transferFraction(state, bytes);
            const note = removing ? "Select again to remove the download. Your saved place is kept." : noteOf(record, state);
            return (
              <li key={record.key} className="downloads-item" data-offline-state={record.latest && state.kind === "ready" ? "update" : state.kind}>
                <p className="eyebrow">{listening ? "Audiobook" : "Ebook"}</p>
                <h2 className="downloads-title">{record.publication ? <a href={readerHref(base, record.id)}>{title}</a> : title}</h2>
                {publication.author ? <p className="downloads-author">{publication.author}</p> : null}
                <p className="downloads-meta" role="status">
                  {rowProblem[record.key] ?? describe(state, bytes)}
                </p>
                {progress ? <progress className="offline-copy-progress" max={1} value={fraction} aria-label={`${title} download progress`} /> : null}
                {note ? <p className="downloads-place">{note}</p> : null}
                <div className="downloads-actions">
                  {record.publication ? (
                    <a className="button button--primary" href={readerHref(base, record.id)}>
                      {listening ? "Listen" : "Read"}
                      <span className="sr-only">: {title}</span>
                    </a>
                  ) : null}
                  {connected && (state.kind === "paused" || state.kind === "failed") ? (
                    <button type="button" className="button" disabled={busy === record.key} onClick={() => void perform("resume", record)}>
                      {state.kind === "paused" ? "Resume" : "Try again"}
                      <span className="sr-only">: {title}</span>
                    </button>
                  ) : null}
                  {connected && state.kind === "ready" && record.latest ? (
                    <button type="button" className="button" disabled={busy === record.key} onClick={() => void perform("update", record)}>
                      Update<span className="sr-only">: {title}</span>
                    </button>
                  ) : null}
                  {connected && (state.kind === "downloading" || state.kind === "paused" || state.kind === "failed") ? (
                    <button type="button" className="button button--subtle" disabled={busy === record.key} onClick={() => void perform("cancel", record)}>
                      Cancel<span className="sr-only">: {title}</span>
                    </button>
                  ) : null}
                  {connected && state.kind === "ready" ? (
                    <button type="button" className={removing ? "button button--danger" : "button button--subtle"} disabled={busy === record.key} onClick={() => void perform("remove", record)}>
                      {removing ? "Remove from this device?" : "Remove"}
                      <span className="sr-only">: {title}</span>
                    </button>
                  ) : null}
                </div>
              </li>
            );
          })}
        </ul>
      ) : null}
      {list && list.rows.length > 0 ? (
        <section className="downloads-storage" aria-labelledby="storage-heading">
          <h2 id="storage-heading">Storage in this browser</h2>
          <p>
            {`${downloads.formatBytes(list.used)} used by ${list.rows.length === 1 ? "1 download" : `${list.rows.length} downloads`}.`}
            {list.free !== null ? ` About ${downloads.formatBytes(list.free)} more is available to this browser.` : ""}
            {` Your account can keep up to ${downloads.formatBytes(downloads.ACCOUNT_LIMIT_BYTES)} here.`}
          </p>
          <p>{downloads.persistenceNote(list.persisted === true)}</p>
        </section>
      ) : null}
      {connected && list && (list.rows.length > 0 || list.others.count > 0) ? (
        <section className="downloads-elsewhere" aria-label="Remove downloads">
          {list.others.count > 0 ? <p>{`Downloads from another account on this browser use ${downloads.formatBytes(list.others.bytes)}. They stay hidden from you.`}</p> : null}
          <div className="downloads-actions">
            {list.others.count > 0 ? (
              <button type="button" className={confirming === "remove_others" ? "button button--danger" : "button button--subtle"} disabled={busy !== null} onClick={() => void perform("remove_others", null)}>
                {confirming === "remove_others" ? "Remove the other account's downloads?" : "Remove other accounts' downloads"}
              </button>
            ) : null}
            {list.rows.length > 0 ? (
              <button type="button" className={confirming === "remove_all" ? "button button--danger" : "button button--subtle"} disabled={busy !== null} onClick={() => void perform("remove_all", null)}>
                {confirming === "remove_all" ? "Remove all downloads from this device?" : "Remove all my downloads"}
              </button>
            ) : null}
          </div>
          {rowProblem["remove_all"] ?? rowProblem["remove_others"] ? <p role="alert">{rowProblem["remove_all"] ?? rowProblem["remove_others"]}</p> : null}
        </section>
      ) : null}
      {previewDownloads ? (
        <section className="downloads-elsewhere" aria-labelledby="preview-heading">
          <h2 id="preview-heading">Saved by the preview reader</h2>
          <p>EPUBs you saved from the preview reader stay in their own list on this device, with their places. Nothing here changes them.</p>
          <a className="button" href={previewDownloads}>
            Open those saved books
          </a>
        </section>
      ) : null}
      {connected ? <InstallApp /> : null}
    </main>
  );
}
