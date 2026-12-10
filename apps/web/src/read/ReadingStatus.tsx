import { useId, useState, type FormEvent } from "react";
import type { ReaderPublication } from "../contract";

type Status = ReaderPublication["reading_status"];

const CHOICES: [Status, string][] = [
  ["unread", "Unread"],
  ["in_progress", "Reading"],
  ["finished", "Finished"],
];

type Props = { address: string; account: string; initial: Status };

async function save(address: string, account: string, status: Status): Promise<string> {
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
    return "The status wasn't saved. Check your connection, then try again.";
  }
  if (response.ok) return "Reading status saved. Your saved place is kept.";
  if (response.type === "opaqueredirect" || response.status === 401) return "Sign in again to save the status.";
  const body = (await response.json().catch(() => null)) as { message?: unknown } | null;
  return typeof body?.message === "string" ? body.message : "The status wasn't saved. Reload the page and try again.";
}

export function ReadingStatus({ address, account, initial }: Props) {
  const field = useId();
  const [status, setStatus] = useState<Status>(initial);
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);
  const submit = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    setBusy(true);
    setMessage(await save(address, account, status));
    setBusy(false);
  };
  return (
    <form className="offline-copy offline-copy--compact read-status" onSubmit={(event) => void submit(event)}>
      <div className="offline-copy-actions">
        <label htmlFor={field}>Reading status</label>
        <select id={field} value={status} onChange={(event) => setStatus(event.currentTarget.value as Status)}>
          {CHOICES.map(([value, label]) => (
            <option key={value} value={value}>
              {label}
            </option>
          ))}
        </select>
        <button type="submit" className="button button--subtle" disabled={busy}>
          Save status
        </button>
      </div>
      <p className="offline-copy-bytes" role="status">
        {message}
      </p>
    </form>
  );
}
