import { useQueryClient } from "@tanstack/react-query";
import { Link } from "@tanstack/react-router";
import { useEffect, useId, useRef, useState } from "react";
import type { BookLocation } from "../api/client";
import type { Book, BookCollection, BookCollectionItem, BookFormat, BookSearch, ContentKind } from "../contract";
import { useBookCollection, useRequestCollection } from "../queries";
import { useServices } from "../services";
import { Cover } from "./Cover";
import { FORMAT_NAMES, STATE_TEXT } from "./formatNames";
import { choiceFor, NO_EXTRAS, RequestExtrasFields } from "./RequestChoices";
import { actionFailure } from "./requestText";

type Format = BookFormat["book_type"];
type Nouns = { one: string; many: string };

const SERIES_SOURCES: Record<string, string> = { comic_vine: "Comic Vine", hardcover: "Hardcover" };
const ISSUES: Nouns = { one: "issue", many: "issues" };
const BOOKS: Nouns = { one: "book", many: "books" };
const PLURAL_FORMATS: Record<Format, string> = { ebook: "ebooks", audiobook: "audiobooks", comicbook: "comics" };
const RELEASE_DATE = /^(\d{4})-(\d{2})-(\d{2})$/;

function seriesSource(book: Book): string | null {
  const source = [book.id, ...book.also].map((id) => id.split(":")[0] ?? "").find((name) => name in SERIES_SOURCES);
  return source ?? null;
}

export function BookSeries({ book, location, search }: { book: Book; location: BookLocation; search: BookSearch }) {
  const source = seriesSource(book);
  const collection = useBookCollection(location, source !== null);
  const { keys } = useServices();
  const client = useQueryClient();
  const checkAgain = () => {
    void collection.refetch();
    void client.invalidateQueries({ queryKey: keys.bookAll(location.source, location.id) });
  };
  if (source === null) return null;
  if (collection.isPending) {
    return (
      <p className="series-loading" role="status">
        Looking for the rest of this series…
      </p>
    );
  }
  if (collection.isError) {
    return (
      <section className="series" aria-labelledby="series-heading">
        <h2 id="series-heading">In this series</h2>
        <p role="alert">The rest of this series could not be loaded from {SERIES_SOURCES[source]}. This page is not affected.</p>
        <button type="button" className="button" aria-disabled={collection.isFetching ? true : undefined} onClick={() => (collection.isFetching ? undefined : void collection.refetch())}>
          {collection.isFetching ? "Trying again…" : "Try again"}
        </button>
      </section>
    );
  }
  if (collection.data === null) return null;
  return <Series key={`${collection.data.source}:${collection.data.id}`} collection={collection.data} location={location} search={search} checking={collection.isFetching} onCheck={checkAgain} />;
}

function itemKey(item: BookCollectionItem): string {
  return `${item.book.source}:${item.book.id}`;
}

function requestableAs(item: BookCollectionItem, format: Format): boolean {
  return item.formats.some((entry) => entry.book_type === format && entry.state === "requestable");
}

function positionLabel(position: string | null, graphic: boolean): string | null {
  if (position === null) return null;
  return graphic ? `Issue #${position}` : `Book ${position}`;
}

function releaseLabel(released: string | null): string | null {
  const parts = released?.match(RELEASE_DATE);
  if (!parts) return released;
  const [, year, month, day] = parts;
  return new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeZone: "UTC" }).format(Date.UTC(Number(year), Number(month) - 1, Number(day)));
}

function countText(count: number, nouns: Nouns): string {
  return `${count} ${count === 1 ? nouns.one : nouns.many}`;
}

type Sent = { count: number; format: Format };

function Series({ collection, location, search, checking, onCheck }: { collection: BookCollection; location: BookLocation; search: BookSearch; checking: boolean; onCheck: () => void }) {
  const graphic = collection.content_kind === "graphic";
  const nouns = graphic ? ISSUES : BOOKS;
  const options = collection.request_options;
  const formats = collection.formats.filter((format) => options.formats.includes(format));
  const selectable = collection.items.filter((item) => formats.some((format) => requestableAs(item, format)));
  const [chosen, setChosen] = useState(() => new Set(selectable.map(itemKey)));
  const [asking, setAsking] = useState<Format | null>(null);
  const [returnTo, setReturnTo] = useState<Format | null>(null);
  const [sent, setSent] = useState<Sent | null>(null);
  const [extras, setExtras] = useState(NO_EXTRAS);
  const request = useRequestCollection(location);
  const selectAll = useRef<HTMLInputElement>(null);
  const confirm = useRef<HTMLButtonElement>(null);
  const done = useRef<HTMLParagraphElement>(null);
  const headingId = useId();
  const buttonsId = useId();
  const picked = selectable.filter((item) => chosen.has(itemKey(item)));
  const everything = selectable.length > 0 && picked.length === selectable.length;
  const some = picked.length > 0 && !everything;

  useEffect(() => {
    if (selectAll.current) selectAll.current.indeterminate = some;
  }, [some]);
  useEffect(() => {
    if (asking !== null) confirm.current?.focus();
  }, [asking]);
  useEffect(() => {
    if (sent !== null) done.current?.focus();
  }, [sent]);
  useEffect(() => {
    if (asking !== null || returnTo === null) return;
    document.getElementById(`${buttonsId}-${returnTo}`)?.focus();
    setReturnTo(null);
  }, [asking, returnTo, buttonsId]);

  const toggle = (key: string, on: boolean) => {
    setChosen((current) => {
      const next = new Set(current);
      if (on) next.add(key);
      else next.delete(key);
      return next;
    });
    setAsking(null);
  };
  const toggleAll = (on: boolean) => {
    setChosen(on ? new Set(selectable.map(itemKey)) : new Set());
    setAsking(null);
  };
  const itemsFor = (format: Format) => picked.filter((item) => requestableAs(item, format));
  const send = (format: Format) => {
    const items = itemsFor(format);
    if (request.isPending || items.length === 0) return;
    setAsking(null);
    request.mutate(
      { choice: choiceFor(format, extras, options), items: items.map(itemKey) },
      {
        onError: () => setReturnTo(format),
        onSuccess: (answer) => {
          setSent({ count: answer.count, format });
          setExtras((current) => ({ ...current, notes: "" }));
          setChosen((current) => new Set([...current].filter((key) => !items.some((item) => itemKey(item) === key))));
        },
      },
    );
  };
  const press = (format: Format) => {
    if (request.isPending) return;
    const count = itemsFor(format).length;
    if (count > 1) setAsking(format);
    else send(format);
  };
  const askingCount = asking === null ? 0 : itemsFor(asking).length;

  return (
    <section className="series" aria-labelledby={headingId}>
      <h2 id={headingId}>
        {graphic ? "Issues" : "Books"} in {collection.title ?? "this series"}
      </h2>
      {selectable.length === 0 ? <p>Every {nouns.one} listed here is already requested or in the library.</p> : <p>Choose the {nouns.many} you want, then request them together. Each one becomes its own request.</p>}
      {collection.truncated ? <p className="series-note">Only the first {collection.items.length} {nouns.many} are listed here.</p> : null}
      <fieldset className="series-choices">
        <legend className="sr-only">Choose {nouns.many} to request</legend>
        {selectable.length > 0 ? (
          <div className="series-toolbar">
            <label className="series-select-all">
              <input ref={selectAll} type="checkbox" checked={everything} onChange={(event) => toggleAll(event.currentTarget.checked)} />
              Select every {nouns.one} that can be requested
            </label>
            <span className="series-count" aria-live="polite">
              {countText(picked.length, nouns)} selected
            </span>
          </div>
        ) : null}
        <ol className="series-list">
          {collection.items.map((item) => (
            <SeriesItem key={itemKey(item)} item={item} formats={collection.formats} graphic={graphic} contentKind={collection.content_kind} search={search} selectable={selectable.includes(item)} checked={chosen.has(itemKey(item))} onToggle={toggle} />
          ))}
        </ol>
      </fieldset>
      {selectable.length > 0 ? (
        <div className="series-actions">
          {asking === null ? (
            <div className="series-buttons">
              {formats.map((format) => {
                const count = itemsFor(format).length;
                const busy = request.isPending || count === 0;
                const accent = formats.length === 1 || options.default_format === format;
                return (
                  <button key={format} id={`${buttonsId}-${format}`} type="button" className={accent ? "button button--primary" : "button"} aria-disabled={busy ? true : undefined} onClick={() => (busy ? undefined : press(format))}>
                    {request.isPending && request.variables?.choice.format === format ? "Requesting…" : `Request ${countText(count, nouns)}${formats.length > 1 ? ` as ${PLURAL_FORMATS[format]}` : ""}`}
                  </button>
                );
              })}
            </div>
          ) : (
            <div className="cancel-confirm" role="group" aria-label={`Request ${countText(askingCount, nouns)}?`}>
              <span>
                Request {countText(askingCount, nouns)}
                {formats.length > 1 ? ` as ${PLURAL_FORMATS[asking]}` : ""}? Each one becomes its own request.
              </span>
              <button ref={confirm} type="button" className="button button--primary" onClick={() => send(asking)}>
                Yes, request {askingCount}
              </button>
              <button
                type="button"
                className="button button--subtle"
                onClick={() => {
                  setReturnTo(asking);
                  setAsking(null);
                }}
              >
                Keep choosing
              </button>
            </div>
          )}
          <RequestExtrasFields options={options} extras={extras} onChange={setExtras} disabled={request.isPending} />
        </div>
      ) : null}
      {request.isError ? (
        <p className="field-error" role="alert">
          {actionFailure(request.error, "The series could not be requested. Nothing was changed.")}
        </p>
      ) : null}
      {sent !== null ? (
        <div className="series-sent">
          <p ref={done} tabIndex={-1} role="status">
            {countText(sent.count, nouns)} queued{formats.length > 1 ? ` as ${PLURAL_FORMATS[sent.format]}` : ""}. Shelfarr adds each one as its own request in the background; any already requested or in the library by then is skipped.
          </p>
          <p>
            <Link to="/requests">See your requests</Link>
            {" · "}
            <button type="button" className="button button--subtle" aria-disabled={checking ? true : undefined} onClick={() => (checking ? undefined : onCheck())}>
              {checking ? "Checking…" : "Check this series again"}
            </button>
          </p>
        </div>
      ) : null}
    </section>
  );
}

function SeriesItem({ item, formats, graphic, contentKind, search, selectable, checked, onToggle }: { item: BookCollectionItem; formats: Format[]; graphic: boolean; contentKind: ContentKind; search: BookSearch; selectable: boolean; checked: boolean; onToggle: (key: string, on: boolean) => void }) {
  const titleId = useId();
  const details = [positionLabel(item.position, graphic), releaseLabel(item.released)].filter(Boolean).join(" · ");
  return (
    <li className="series-item">
      {selectable ? <input type="checkbox" checked={checked} aria-labelledby={titleId} onChange={(event) => onToggle(itemKey(item), event.currentTarget.checked)} /> : <span className="series-check" aria-hidden="true" />}
      <Cover publication={{ title: item.title, author: null, book_type: "ebook", cover: item.cover }} />
      <div className="series-copy">
        <Link id={titleId} to="/books/$source/$sourceId" params={{ source: item.book.source, sourceId: item.book.id }} search={{ ...(search.q === undefined ? {} : { q: search.q, ...(search.kind ? { kind: search.kind } : {}) }), content_kind: contentKind }}>
          {item.title}
        </Link>
        {details ? <p className="discover-meta">{details}</p> : null}
        <ul className="discover-formats" aria-label="On this server">
          {item.formats
            .filter((format) => formats.includes(format.book_type))
            .map((format) => (
              <li key={format.book_type} className={`format-chip format-chip--${format.state}`}>
                {FORMAT_NAMES[format.book_type]}: {STATE_TEXT[format.state]}
              </li>
            ))}
        </ul>
      </div>
    </li>
  );
}
