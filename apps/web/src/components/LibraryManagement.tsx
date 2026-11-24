import { useEffect, useRef } from "react";
import { unconfirmed } from "../api/errors";
import type { LibraryManagement } from "../contract";
import type { useRetryPostProcessing } from "../queries";
import { focusLeftThePage } from "./CopyTable";
import { actionFailure } from "./requestText";

export type Retry = ReturnType<typeof useRetryPostProcessing>;

const RETRY_FAILED = "Post-processing could not be retried. Nothing was changed.";

export function LibraryFileManagement({ publicationId, management, retry }: { publicationId: string; management: LibraryManagement; retry: Retry }) {
  return (
    <div className="file-management">
      <div className="file-location">
        <h3>Location on disk</h3>
        <code className="file-path">{management.file_location}</code>
      </div>
      {management.attention ? <PostProcessingAttention publicationId={publicationId} attention={management.attention} retry={retry} /> : null}
    </div>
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
