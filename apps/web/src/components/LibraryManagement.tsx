import { useEffect, useId, useRef, useState } from "react";
import { failureKind } from "../api/errors";
import type { LibraryManagement, PublicationDetail } from "../contract";
import { useRemoveFromLibrary, useRetryPostProcessing } from "../queries";
import { focusLeftThePage } from "./CopyTable";
import { actionFailure } from "./requestText";

export type LibraryRemoved = { id: string; title: string; filesDeleted: boolean };

type Props = { publication: PublicationDetail; management: LibraryManagement; onRemoved: (removed: LibraryRemoved) => void };

export function LibraryFileManagement({ publication, management, onRemoved }: Props) {
  const locationId = useId();
  const retry = useRetryPostProcessing(publication.id);
  return (
    <div className="file-management">
      <div className="file-location">
        <h3 id={locationId}>Location on disk</h3>
        <code className="file-path" aria-labelledby={locationId}>
          {management.file_location}
        </code>
      </div>
      {management.attention ? <PostProcessingAttention attention={management.attention} retry={retry} /> : null}
      {retry.data ? <p role="status">{retry.data.retry.message}</p> : null}
      {retry.isError ? <ManagementFailure error={retry.error} fallback="Post-processing could not be retried. Nothing was changed." /> : null}
      <RemoveFromLibrary publication={publication} management={management} onRemoved={onRemoved} />
    </div>
  );
}

function PostProcessingAttention({ attention, retry }: { attention: NonNullable<LibraryManagement["attention"]>; retry: ReturnType<typeof useRetryPostProcessing> }) {
  const headingId = useId();
  return (
    <section className="file-attention" aria-labelledby={headingId}>
      <h3 id={headingId}>Needs attention</h3>
      <p>{attention.issue}</p>
      {attention.retryable ? (
        <button type="button" className="button" aria-disabled={retry.isPending ? true : undefined} onClick={() => (retry.isPending ? undefined : retry.mutate(undefined))}>
          {retry.isPending ? "Retrying…" : "Retry post-processing"}
        </button>
      ) : (
        <p className="field-hint">No finished download is waiting to be processed again, so there is nothing to retry here.</p>
      )}
    </section>
  );
}

function ManagementFailure({ error, fallback }: { error: unknown; fallback: string }) {
  const text = failureKind(error) === "not_found" ? "This book is no longer in the library, or this account can no longer manage it. The page now shows what this account can see." : actionFailure(error, fallback);
  return (
    <p className="field-error" role="alert">
      {text}
    </p>
  );
}

function requestConsequence(count: number): string {
  if (count === 0) return "";
  if (count === 1) return " Its request is removed too, and any download-client job for it is stopped.";
  return ` Its ${count} requests are removed too, and any download-client jobs for them are stopped.`;
}

function RemoveFromLibrary({ publication, management, onRemoved }: Props) {
  const remove = useRemoveFromLibrary(publication.id);
  const [askedOn, setAskedOn] = useState<string | null>(null);
  const [deleteFiles, setDeleteFiles] = useState(false);
  const [lapsed, setLapsed] = useState(false);
  const ask = useRef<HTMLButtonElement>(null);
  const keep = useRef<HTMLButtonElement>(null);
  const wasAsking = useRef(false);
  const headingId = useId();
  const questionId = useId();
  const consequenceId = useId();
  const filesId = useId();
  const filesHintId = useId();
  const asking = askedOn !== null && (askedOn === management.revision || remove.isPending);
  const platform = management.removal.library_platform;
  const requests = management.removal.requests;

  useEffect(() => {
    if (asking || askedOn === null) return;
    setAskedOn(null);
    setDeleteFiles(false);
    setLapsed(true);
  }, [asking, askedOn]);
  useEffect(() => {
    if (asking) keep.current?.focus();
    else if (wasAsking.current && focusLeftThePage()) ask.current?.focus();
    wasAsking.current = asking;
  }, [asking]);

  const open = () => {
    remove.reset();
    setDeleteFiles(false);
    setLapsed(false);
    setAskedOn(management.revision);
  };
  const close = () => {
    if (!remove.isPending) setAskedOn(null);
  };
  const confirm = () => {
    if (remove.isPending || askedOn === null) return;
    remove.mutate(
      { expected_revision: askedOn, delete_files: deleteFiles },
      { onSuccess: (answer) => onRemoved({ id: publication.id, title: publication.title, filesDeleted: answer.removed.files_deleted }) },
    );
  };

  return (
    <section className="file-removal" aria-labelledby={headingId}>
      <h3 id={headingId}>Remove from the library</h3>
      {asking ? (
        <div className="cancel-confirm withdraw-confirm" role="group" aria-labelledby={questionId} aria-describedby={consequenceId} aria-busy={remove.isPending ? true : undefined}>
          <p id={questionId}>Remove “{publication.title}” from the library?</p>
          <div id={consequenceId} className="withdraw-consequence">
            <p>
              The book leaves everyone's library.
              {requestConsequence(requests)}
            </p>
            <div className="check-field">
              <input id={filesId} type="checkbox" checked={deleteFiles} disabled={remove.isPending} aria-describedby={filesHintId} onChange={(event) => setDeleteFiles(event.currentTarget.checked)} />
              <label htmlFor={filesId}>Also delete its files from disk{platform ? ` and from ${platform}` : ""}</label>
              <p id={filesHintId} className="field-hint">
                {deleteFiles
                  ? `Shelfarr deletes the files at the location above${platform ? ` and asks ${platform} to remove the item` : ""}. Files outside the library folders are never deleted; if the files can't be removed safely, the book stays in the library.`
                  : `Only the library record is removed. The files stay on disk at the location above${platform ? ` and in ${platform}` : ""}.`}
              </p>
            </div>
          </div>
          <span className="withdraw-buttons">
            <button type="button" className="button button--danger" aria-disabled={remove.isPending ? true : undefined} onClick={confirm}>
              {remove.isPending ? "Removing…" : deleteFiles ? "Yes, remove it and delete its files" : "Yes, remove it"}
            </button>
            <button ref={keep} type="button" className="button button--subtle" aria-disabled={remove.isPending ? true : undefined} onClick={close}>
              Keep it
            </button>
          </span>
        </div>
      ) : (
        <button ref={ask} type="button" className="button button--subtle button--danger" onClick={open}>
          Remove from the library<span className="sr-only"> “{publication.title}”</span>
        </button>
      )}
      {lapsed && !remove.isError ? <p role="status">This book changed while you were deciding. Check what removing it does now and ask again.</p> : null}
      {remove.isError ? <ManagementFailure error={remove.error} fallback="The book was not removed. The page now shows it as it is." /> : null}
    </section>
  );
}
