import { useEffect, useId, useRef, useState } from "react";
import { Link } from "@tanstack/react-router";
import { unconfirmed } from "../api/errors";
import type { LibraryManagement } from "../contract";
import type { useRemoveFromLibrary, useRetryPostProcessing } from "../queries";
import { focusLeftThePage } from "./CopyTable";
import { actionFailure } from "./requestText";

export type Retry = ReturnType<typeof useRetryPostProcessing>;
export type Removal = ReturnType<typeof useRemoveFromLibrary>;

const RETRY_FAILED = "Post-processing could not be retried. Nothing was changed.";
const REMOVAL_FAILED = "The book could not be removed. The page now shows its current state.";
const REMOVAL_UNCONFIRMED = "The server did not confirm the removal. The page now shows whether the book is still in the library.";

export function LibraryFileManagement({ publicationId, title, management, retry, removal }: { publicationId: string; title: string; management: LibraryManagement; retry: Retry; removal: Removal }) {
  return (
    <div className="file-management">
      <div className="file-location">
        <h3>Location on disk</h3>
        <code className="file-path">{management.file_location}</code>
      </div>
      {management.attention ? <PostProcessingAttention publicationId={publicationId} attention={management.attention} retry={retry} /> : null}
      {management.removal ? <RemoveFromLibrary publicationId={publicationId} title={title} removal={management.removal} confirm={removal} /> : null}
    </div>
  );
}

function RemoveFromLibrary({ publicationId, title, removal, confirm }: { publicationId: string; title: string; removal: NonNullable<LibraryManagement["removal"]>; confirm: Removal }) {
  const [askedFor, setAskedFor] = useState<string | null>(null);
  const heading = useId();
  const start = useRef<HTMLButtonElement>(null);
  const prompt = useRef<HTMLSpanElement>(null);
  const wasAsking = useRef(false);
  const asking = askedFor !== null && askedFor === removal.revision;
  const forThisBook = confirm.variables?.id === publicationId;
  const pending = confirm.isPending && forThisBook;
  useEffect(() => {
    if (askedFor !== null && askedFor !== removal.revision) setAskedFor(null);
  }, [askedFor, removal.revision]);
  useEffect(() => {
    if (asking) prompt.current?.focus();
    else if (wasAsking.current && focusLeftThePage()) start.current?.focus();
    wasAsking.current = asking;
  }, [asking]);
  const question = `Remove ${title} from the library and keep its files?`;

  return (
    <section className="file-removal" aria-labelledby={heading}>
      <h3 id={heading}>Remove from the library</h3>
      <p>Removes {title}, its requests and their uploads from Shelfarr and stops their download client jobs. The book's library files stay on disk at the location shown above.</p>
      {asking || pending ? (
        <div className="removal-confirm" role="group" aria-label={question}>
          <span ref={prompt} className="removal-question" tabIndex={-1}>
            {question}
          </span>
          <button
            type="button"
            className="button button--danger"
            aria-disabled={pending ? true : undefined}
            aria-busy={pending}
            onClick={() => (pending ? undefined : confirm.mutate({ id: publicationId, title, revision: removal.revision }))}
          >
            {pending ? "Removing…" : "Remove and keep files"}
          </button>
          <button type="button" className="button button--subtle" aria-disabled={pending ? true : undefined} onClick={() => (pending ? undefined : setAskedFor(null))}>
            Keep the book
          </button>
        </div>
      ) : (
        <button ref={start} type="button" className="button button--subtle button--danger" onClick={() => setAskedFor(removal.revision)}>
          Remove from library
        </button>
      )}
      {forThisBook && confirm.isError ? (
        <p className="field-error" role="alert">
          {unconfirmed(confirm.error) ? REMOVAL_UNCONFIRMED : actionFailure(confirm.error, REMOVAL_FAILED)}
        </p>
      ) : null}
    </section>
  );
}

export function RemovedFromLibrary({ title, message }: { title: string; message: string }) {
  const heading = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    heading.current?.focus();
  }, []);
  return (
    <section className="details">
      <div className="state state--empty" role="status">
        <h1 ref={heading} tabIndex={-1}>
          {title} was removed from the library
        </h1>
        <p>{message}</p>
        <div className="state-actions">
          <Link to="/library" className="button button--primary">
            Back to the library
          </Link>
        </div>
      </div>
    </section>
  );
}

export function RetryOutcome({ publicationId, retry }: { publicationId: string; retry: Retry }) {
  const outcome = useRef<HTMLParagraphElement>(null);
  const answered = retry.variables === publicationId && retry.isSuccess;
  useEffect(() => {
    if (answered && focusLeftThePage()) outcome.current?.focus();
  }, [answered]);
  if (retry.variables !== publicationId) return null;
  if (retry.data) {
    return (
      <p ref={outcome} tabIndex={-1} role="status">
        {retry.data.retry.message}
      </p>
    );
  }
  if (retry.isError) {
    return (
      <p className="field-error" role="alert">
        {unconfirmed(retry.error) ? "The server did not confirm the retry. Reload to check its status." : actionFailure(retry.error, RETRY_FAILED)}
      </p>
    );
  }
  return null;
}

function PostProcessingAttention({ publicationId, attention, retry }: { publicationId: string; attention: NonNullable<LibraryManagement["attention"]>; retry: Retry }) {
  const pending = retry.isPending && retry.variables === publicationId;
  return (
    <div className="file-attention">
      <h3>Needs attention</h3>
      <p>{attention.issue}</p>
      {attention.retryable ? (
        <button type="button" className="button" aria-disabled={pending ? true : undefined} onClick={() => (pending ? undefined : retry.mutate(publicationId))}>
          {pending ? "Retrying…" : "Retry post-processing"}
        </button>
      ) : (
        <p className="field-hint">No finished download is waiting to be processed again, so there is nothing to retry here.</p>
      )}
    </div>
  );
}
