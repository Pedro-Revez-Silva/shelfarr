import { useEffect, useRef } from "react";
import type { LibraryManagement } from "../contract";
import { useRetryPostProcessing } from "../queries";
import { focusLeftThePage } from "./CopyTable";
import { actionFailure } from "./requestText";

type Retry = ReturnType<typeof useRetryPostProcessing>;

const RETRY_FAILED = "Post-processing could not be retried. Nothing was changed.";

export function LibraryFileManagement({ publicationId, management }: { publicationId: string; management: LibraryManagement }) {
  const retry = useRetryPostProcessing(publicationId);
  const outcome = useRef<HTMLParagraphElement>(null);
  useEffect(() => {
    if (retry.isSuccess && focusLeftThePage()) outcome.current?.focus();
  }, [retry.isSuccess]);
  return (
    <div className="file-management">
      <div className="file-location">
        <h3>Location on disk</h3>
        <code className="file-path">{management.file_location}</code>
      </div>
      {management.attention ? <PostProcessingAttention attention={management.attention} retry={retry} /> : null}
      {retry.data ? (
        <p ref={outcome} tabIndex={-1} role="status">
          {retry.data.retry.message}
        </p>
      ) : null}
      {retry.isError ? (
        <p className="field-error" role="alert">
          {actionFailure(retry.error, RETRY_FAILED)}
        </p>
      ) : null}
    </div>
  );
}

function PostProcessingAttention({ attention, retry }: { attention: NonNullable<LibraryManagement["attention"]>; retry: Retry }) {
  return (
    <div className="file-attention">
      <h3>Needs attention</h3>
      <p>{attention.issue}</p>
      {attention.retryable ? (
        <button type="button" className="button" aria-disabled={retry.isPending ? true : undefined} onClick={() => (retry.isPending ? undefined : retry.mutate())}>
          {retry.isPending ? "Retrying…" : "Retry post-processing"}
        </button>
      ) : (
        <p className="field-hint">No finished download is waiting to be processed again, so there is nothing to retry here.</p>
      )}
    </div>
  );
}
