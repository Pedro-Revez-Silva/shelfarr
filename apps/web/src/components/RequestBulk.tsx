import { Link } from "@tanstack/react-router";
import { useEffect, useId, useRef, useState, type ReactNode } from "react";
import type { RequestBulkAction, RequestBulkAnswer, RequestBulkOutcome, RequestList, RequestSummary } from "../contract";
import { useBulkRequests } from "../requestActions";
import { focusLeftThePage } from "./CopyTable";
import { actionFailure, BOOK_TYPE_LABELS } from "./requestText";

export type BulkOffer = NonNullable<RequestList["bulk"]>;

export function selectable(request: RequestSummary): boolean {
  return Boolean(request.bulk && (request.bulk.retry || request.bulk.cancel));
}

function rowName(id: string, title: string, bookType: RequestSummary["book_type"] | undefined, requester?: string): string {
  const named = bookType ? `${title} (${BOOK_TYPE_LABELS[bookType]})` : title;
  return `${requester ? `${named}, requested by ${requester}` : named}, request ${id}`;
}

function requesterOf(row: RequestSummary): string | undefined {
  return row.requested_by ? row.requested_by.name || "an account without a name" : undefined;
}

export function summaryName(row: RequestSummary): string {
  return rowName(row.id, row.title, row.book_type, requesterOf(row));
}

type Asking = { kind: "cancel"; rows: RequestSummary[]; seen: string } | { kind: "retry_all"; seen: string } | null;

const DONE_WORDS: Record<RequestBulkAction, { done: string; refused: string }> = {
  retry: { done: "Retried", refused: "Not retried" },
  retry_all: { done: "Retried", refused: "Not retried" },
  cancel: { done: "Cancelled", refused: "Not cancelled" },
};

const OUTCOME_WORDS: Record<Exclude<RequestBulkOutcome, "done" | "refused">, string> = {
  changed: "Left as it is",
  missing: "No longer exists",
  failed: "Not changed",
  unconfirmed: "Not finished",
};

function versions(rows: RequestSummary[]): string {
  return rows.map((row) => `${row.id}:${row.bulk?.revision ?? ""}`).join(",");
}

export function BulkActions({ offer, rows, choosable, query, onSelectAll, onFinished }: { offer: BulkOffer; rows: RequestSummary[]; choosable: RequestSummary[]; query: string | undefined; onSelectAll: (all: boolean) => void; onFinished: () => void }) {
  const bulk = useBulkRequests();
  const [asking, setAsking] = useState<Asking>(null);
  const [lapsed, setLapsed] = useState(false);
  const [report, setReport] = useState<RequestBulkAnswer | null>(null);
  const headingId = useId();
  const allId = useId();
  const all = useRef<HTMLInputElement>(null);
  const retryable = rows.filter((row) => row.bulk?.retry);
  const cancellable = rows.filter((row) => row.bulk?.cancel);
  const everyone = choosable.length > 0 && rows.length === choosable.length;
  const some = rows.length > 0 && !everyone;
  const current = asking?.kind === "cancel" ? versions(cancellable) : asking?.kind === "retry_all" ? String(offer.retry_all) : null;

  useEffect(() => {
    if (all.current) all.current.indeterminate = some;
  }, [some]);
  useEffect(() => {
    if (!asking || bulk.isPending || current === asking.seen) return;
    setAsking(null);
    setLapsed(true);
  }, [asking, current, bulk.isPending]);

  const ask = (next: Asking) => {
    setLapsed(false);
    setAsking(next);
  };
  const send = (action: RequestBulkAction, chosen: RequestSummary[]) => {
    if (bulk.isPending) return;
    setReport(null);
    setLapsed(false);
    bulk.mutate(
      { action, rows: chosen.map((row) => ({ id: row.id, revision: row.bulk?.revision ?? "" })) },
      {
        onSuccess: (answer) => {
          setReport(answer);
          setAsking(null);
          onFinished();
        },
      },
    );
  };
  const confirming = asking?.kind === "cancel" ? asking.rows : [];

  return (
    <section className="bulk-actions" aria-labelledby={headingId} aria-busy={bulk.isPending ? true : undefined}>
      <h2 id={headingId}>Act on several requests</h2>
      <p className="field-hint">Retry starts a new search for each request, or retries its import. Cancel stops each request; if a download is running, Shelfarr asks the download client to remove it and its files. Each request is checked again when you act, and one that changed since this page was read is left as it is.</p>
      {choosable.length > 0 ? (
        <div className="check-field">
          <input ref={all} id={allId} type="checkbox" checked={everyone} disabled={bulk.isPending} onChange={(event) => onSelectAll(event.currentTarget.checked)} />
          <label htmlFor={allId}>Select every request on this page ({choosable.length})</label>
        </div>
      ) : null}
      <p className="bulk-summary">{selectionSentence(rows.length, retryable.length, cancellable.length)}</p>
      <div className="copy-actions bulk-buttons" role="group" aria-label="Bulk actions">
        <button type="button" className="button button--subtle" aria-disabled={bulk.isPending || retryable.length === 0 ? true : undefined} onClick={() => (retryable.length === 0 ? undefined : send("retry", retryable))}>
          {bulk.isPending && bulk.variables?.action === "retry" ? "Retrying…" : `Retry selected (${retryable.length})`}
        </button>
        <Ask
          open={asking?.kind === "cancel"}
          label={`Cancel selected (${cancellable.length})`}
          unavailable={cancellable.length === 0}
          busy={bulk.isPending}
          onOpen={() => ask({ kind: "cancel", rows: cancellable, seen: versions(cancellable) })}
          onClose={() => setAsking(null)}
          question={`Cancel ${count(confirming.length)}?`}
          confirm={bulk.isPending ? "Cancelling…" : `Yes, cancel ${count(confirming.length)}`}
          onConfirm={() => send("cancel", confirming)}
        >
          <p>Each one stops and moves to Cancelled, where it can still be retried. If a download is running, Shelfarr asks the download client to remove it and its files, and says so for any request whose client did not confirm it. Files already in the library stay.</p>
          <ul className="bulk-titles">
            {confirming.map((row) => (
              <li key={row.id}>{summaryName(row)}</li>
            ))}
          </ul>
        </Ask>
        <Ask
          open={asking?.kind === "retry_all"}
          label={`Retry all eligible (${offer.retry_all})`}
          unavailable={offer.retry_all === 0}
          busy={bulk.isPending}
          onOpen={() => ask({ kind: "retry_all", seen: String(offer.retry_all) })}
          onClose={() => setAsking(null)}
          question={`Retry ${count(offer.retry_all)} that need attention?`}
          confirm={bulk.isPending ? "Retrying…" : `Yes, retry ${count(offer.retry_all)}`}
          onConfirm={() => send("retry_all", [])}
        >
          <p>This reaches every request that needs attention and can be retried, on every page{query ? ", including those your search hides" : ""}, not only the ones selected here. Cancelled requests are not retried.</p>
        </Ask>
      </div>
      <div role="status" className="bulk-report">
        {lapsed ? <p>The requests changed while you were deciding, so nothing was sent. Check them and ask again.</p> : null}
        {report ? <Report answer={report} /> : null}
      </div>
      {bulk.isError ? (
        <p className="field-error" role="alert">
          {actionFailure(bulk.error, "Shelfarr could not confirm what happened. The list now shows each request as it is; check it before trying again.")}
        </p>
      ) : null}
    </section>
  );
}

function Ask({ open, label, unavailable, busy, onOpen, onClose, question, confirm, onConfirm, children }: { open: boolean; label: string; unavailable: boolean; busy: boolean; onOpen: () => void; onClose: () => void; question: string; confirm: string; onConfirm: () => void; children: ReactNode }) {
  const ask = useRef<HTMLButtonElement>(null);
  const keep = useRef<HTMLButtonElement>(null);
  const wasOpen = useRef(false);
  const questionId = useId();
  useEffect(() => {
    if (open) keep.current?.focus();
    else if (wasOpen.current && focusLeftThePage()) ask.current?.focus();
    wasOpen.current = open;
  }, [open]);
  if (!open) {
    return (
      <button ref={ask} type="button" className="button button--subtle" aria-disabled={busy || unavailable ? true : undefined} onClick={() => (busy || unavailable ? undefined : onOpen())}>
        {label}
      </button>
    );
  }
  return (
    <div className="cancel-confirm withdraw-confirm" role="group" aria-labelledby={questionId}>
      <p id={questionId}>{question}</p>
      <div className="withdraw-consequence">{children}</div>
      <span className="withdraw-buttons">
        <button type="button" className="button button--danger" aria-disabled={busy ? true : undefined} onClick={() => (busy ? undefined : onConfirm())}>
          {confirm}
        </button>
        <button ref={keep} type="button" className="button button--subtle" aria-disabled={busy ? true : undefined} onClick={() => (busy ? undefined : onClose())}>
          Keep them
        </button>
      </span>
    </div>
  );
}

function Report({ answer }: { answer: RequestBulkAnswer }) {
  const words = DONE_WORDS[answer.action];
  const done = answer.results.filter((row) => row.outcome === "done").length;
  return (
    <>
      <p className="bulk-outcome">{reportSentence(answer.action, done, answer.results.length)}</p>
      {answer.results.length > 0 ? (
        <ul className="bulk-results">
          {answer.results.map((row) => (
            <li key={row.id} className={`bulk-result bulk-result--${row.outcome}`}>
              <strong>{row.outcome === "done" ? words.done : row.outcome === "refused" ? words.refused : OUTCOME_WORDS[row.outcome]}</strong>:{" "}
              {row.outcome === "missing" ? (
                `Request ${row.id}`
              ) : (
                <Link to="/requests/$requestId" params={{ requestId: row.id }}>
                  {row.title ? rowName(row.id, row.title, row.book_type, row.requested_by) : `Request ${row.id}`}
                </Link>
              )}
              {row.message ? <span className="bulk-reason"> {row.message}</span> : null}
            </li>
          ))}
        </ul>
      ) : null}
    </>
  );
}

function count(total: number): string {
  return total === 1 ? "1 request" : `${total} requests`;
}

function selectionSentence(selected: number, retryable: number, cancellable: number): string {
  if (selected === 0) return "No requests selected.";
  return `${count(selected)} selected on this page: ${retryable} can be retried, ${cancellable} can be cancelled.`;
}

function reportSentence(action: RequestBulkAction, done: number, total: number): string {
  if (action === "retry_all") return total === 0 ? "No request needed retrying." : `Retried ${done} of ${count(total)} that needed attention.`;
  return `${action === "cancel" ? "Cancelled" : "Retried"} ${done} of ${count(total)} selected.`;
}
