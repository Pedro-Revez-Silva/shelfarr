import { useId, useState, type ReactNode } from "react";
import type { RequestChoice } from "../api/client";
import type { BookFormat, BookRequestResult, RequestOptions } from "../contract";

export type RequestFormat = RequestChoice["format"];
export type RequestExtras = { language: string | null; notes: string };

type FormatState = Pick<BookFormat, "book_type" | "state">;

export const FALLBACK_OPTIONS: RequestOptions = { formats: ["ebook"], default_format: "ebook", default_language: "", languages: [], note_limit: 0 };

export const NOUNS: Record<BookFormat["book_type"], string> = { ebook: "ebook", audiobook: "audiobook", comicbook: "comic" };

export function requestLabel(format: RequestFormat): string {
  return format === "both" ? "Request ebook and audiobook" : `Request ${NOUNS[format]}`;
}

export function offered(format: FormatState, options: RequestOptions): boolean {
  return format.state === "requestable" && options.formats.includes(format.book_type);
}

export function RequestFormatForm({ formats, options, title, busy, pending, failed, onRequest, children }: {
  formats: readonly FormatState[];
  options: RequestOptions;
  title: string;
  busy: boolean;
  pending: boolean;
  failed: boolean;
  onRequest: (format: RequestFormat) => void;
  children?: ReactNode;
}) {
  const [selected, setSelected] = useState<BookFormat["book_type"][]>([]);
  const available = formats.filter((format) => offered(format, options)).map((format) => format.book_type);
  const chosen = available.filter((format) => selected.includes(format));
  const format = available[0] === "comicbook" ? "comicbook" : chosen.length > 1 ? "both" : chosen[0];
  if (available.length === 0) return null;

  return (
    <form className="request-format-form" aria-label={`Request formats for ${title}`} onSubmit={(event) => {
      event.preventDefault();
      if (format && !busy) onRequest(format);
    }}>
      {format !== "comicbook" ? <fieldset className="request-format-choices" disabled={busy}>
        <legend>Choose formats</legend>
        {available.map((type) => (
          <label key={type}>
            <input type="checkbox" name="formats" value={type} disabled={busy} checked={selected.includes(type)} onChange={(event) => {
              const checked = event.target.checked;
              setSelected((current) => checked ? [...current, type] : current.filter((value) => value !== type));
            }} />
            {NOUNS[type].charAt(0).toUpperCase() + NOUNS[type].slice(1)}
          </label>
        ))}
      </fieldset> : null}
      {children}
      <button type="submit" className="button button--primary" aria-disabled={!format || busy ? true : undefined}>
        {pending ? "Requesting…" : failed && format ? "Try requesting again" : format ? requestLabel(format) : "Request"}
        <span className="sr-only"> of {title}</span>
      </button>
    </form>
  );
}

export const NO_EXTRAS: RequestExtras = { language: null, notes: "" };

export function choiceFor(format: RequestFormat, extras: RequestExtras, options: RequestOptions): RequestChoice {
  const notes = extras.notes.trim();
  return {
    format,
    language: extras.language !== null && extras.language !== options.default_language && options.languages.some((language) => language.code === extras.language) ? extras.language : undefined,
    notes: notes === "" || options.note_limit === 0 ? undefined : notes,
  };
}

export function offersLanguage(options: RequestOptions): boolean {
  return options.languages.length > 1;
}

export function RequestExtrasFields({ options, extras, onChange, disabled }: { options: RequestOptions; extras: RequestExtras; onChange: (extras: RequestExtras) => void; disabled: boolean }) {
  const languageId = useId();
  const notesId = useId();
  const hintId = useId();
  const language = offersLanguage(options);
  if (!language && options.note_limit === 0) return null;
  return (
    <details className="request-extras">
      <summary>{language ? "Language and note" : "Add a note"}</summary>
      <div className="request-extras-fields">
        {language ? (
          <div className="field">
            <label htmlFor={languageId}>Language</label>
            <select id={languageId} name="language" value={extras.language ?? options.default_language} disabled={disabled} onChange={(event) => onChange({ ...extras, language: event.target.value })}>
              {options.languages.map((choice) => (
                <option key={choice.code} value={choice.code}>
                  {choice.code === options.default_language ? `${choice.name} (server default)` : choice.name}
                </option>
              ))}
            </select>
          </div>
        ) : null}
        {options.note_limit > 0 ? (
          <div className="field">
            <label htmlFor={notesId}>Note (optional)</label>
            <textarea
              id={notesId}
              name="notes"
              rows={3}
              maxLength={options.note_limit}
              value={extras.notes}
              disabled={disabled}
              aria-describedby={hintId}
              onChange={(event) => onChange({ ...extras, notes: event.target.value })}
            />
            <p id={hintId} className="field-hint">
              A specific edition or narrator, for example. Up to {options.note_limit} characters.
            </p>
          </div>
        ) : null}
      </div>
    </details>
  );
}

export function rejectedFormats(results: readonly BookRequestResult[] | undefined): BookRequestResult[] {
  return (results ?? []).filter((result) => result.outcome === "rejected");
}

export function outcomeSentence(results: readonly BookRequestResult[] | undefined, formats: readonly FormatState[]): string {
  const created = (results ?? []).filter((result) => result.outcome === "created").map((result) => NOUNS[result.book_type]);
  if (created.length > 0) {
    const names = created.join(" and ");
    return `${names.charAt(0).toUpperCase()}${names.slice(1)} requested.`;
  }
  const existing = (results ?? []).map((result) => formats.find((format) => format.book_type === result.book_type)?.state);
  return existing.length > 0 && existing.every((state) => state === "in_library") ? "Already in the library." : "Already requested.";
}

export function RejectedFormats({ results }: { results: readonly BookRequestResult[] | undefined }) {
  const rejected = rejectedFormats(results);
  if (rejected.length === 0) return null;
  return (
    <ul className="field-error request-rejections" role="alert">
      {rejected.map((result) => (
        <li key={result.book_type}>
          The {NOUNS[result.book_type]} was not requested: {result.message ?? "the server refused it."}
        </li>
      ))}
    </ul>
  );
}
