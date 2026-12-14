import { clockTime, describePlace } from "../reader/progress";
import type { PlaceStatus } from "./progress";

type Props = {
  status: PlaceStatus;
  onRetry: () => void;
  onKeep: () => void;
  onUseRemote: () => void;
  onDismiss: () => void;
};

const ATTENTION = new Set<PlaceStatus["kind"]>(["offline", "signin", "reload", "rejected", "storage", "conflict"]);
const RETRYABLE = new Set<PlaceStatus["kind"]>(["offline", "signin", "reload", "rejected"]);

function message(status: PlaceStatus): string {
  switch (status.kind) {
    case "idle":
      return "Your place is saved when you turn a page, seek, pause or change track.";
    case "kept":
      return "Saved on this device. Syncing to your account…";
    case "syncing":
      return "Saving to your account…";
    case "saved":
      return "Your place is saved to your account.";
    case "offline":
      return "Saved on this device. It will sync when you're back online.";
    case "signin":
      return "Saved on this device. Sign in again to sync it to your account.";
    case "reload":
      return "Saved on this device. Reload the page to sync it to your account.";
    case "storage":
      return "This browser isn't keeping your place. Keep this page open until it says saved.";
    case "rejected":
      return `Your account didn't accept this place. It is kept on this device.${status.message ? ` ${status.message}` : ""}`;
    case "remote":
      return `A later place was saved on another device (${describePlace(status.remote, clockTime)}).`;
    case "conflict":
      return `Another device saved a different place (${describePlace(status.remote, clockTime)}; this device: ${describePlace(status.local, clockTime)}). Which place would you like to keep?`;
  }
}

const SHORT: Partial<Record<PlaceStatus["kind"], string>> = { idle: "Autosave on", kept: "Syncing…", syncing: "Saving…", saved: "Saved" };

export function PlaceStatusView({ status, onRetry, onKeep, onUseRemote, onDismiss }: Props) {
  const urgent = ATTENTION.has(status.kind);
  const short = urgent ? undefined : SHORT[status.kind];
  return (
    <div className={`save-status${urgent ? " save-status--attention" : short ? " save-status--compact" : ""}`} data-state={status.kind}>
      <p role={urgent ? "alert" : status.kind === "remote" ? "status" : undefined} className="save-status-text">
        {short ? (
          <span className="save-status-short" aria-hidden="true">
            {short}
          </span>
        ) : null}
        <span className="save-status-full">{message(status)}</span>
      </p>
      {RETRYABLE.has(status.kind) ? (
        <button type="button" className="button" onClick={onRetry}>
          Retry saving
        </button>
      ) : null}
      {status.kind === "remote" ? (
        <span className="save-status-actions">
          <button type="button" className="button button--primary" onClick={onUseRemote}>
            Go to that place
          </button>
          <button type="button" className="button button--subtle" onClick={onDismiss}>
            Stay here
          </button>
        </span>
      ) : null}
      {status.kind === "conflict" ? (
        <span className="save-status-actions">
          <button type="button" className="button button--primary" onClick={onKeep}>
            Keep this device's place
          </button>
          <button type="button" className="button" onClick={onUseRemote}>
            Use the other place
          </button>
        </span>
      ) : null}
    </div>
  );
}
