import { getRouteApi, Link, useNavigate } from "@tanstack/react-router";
import { useEffect, useId, useRef, useState, type FormEvent } from "react";
import { ApiError, failureKind } from "../api/errors";
import type { BookSearch, CatalogueAnswer, CatalogueItem, CatalogueKind, RequestOptions } from "../contract";
import { useCatalogue, useLibrary, useRequestBook } from "../queries";
import { actionFailure } from "./requestText";
import { choiceFor, NO_EXTRAS, offersLanguage, outcomeSentence, RejectedFormats, RequestExtrasFields, RequestFormatForm, offered, type RequestFormat } from "./RequestChoices";
import { FORMAT_NAMES, STATE_TEXT } from "./formatNames";
import { Cover } from "./Cover";
import { FindTabs, YourRequests } from "./FindRequests";
import { Shelves } from "../browse/Shelves";
import { checkQuery, MAX_QUERY_CHARACTERS } from "./DiscoverPage";
import { PublicationCard } from "./PublicationCard";
import { PageHeading } from "./PageHeading";
import { EmptyState, ErrorPanel, Loading } from "./States";

const routeApi = getRouteApi("/find");

export function CatalogueSearch() {
  const { q, kind = "all" } = routeApi.useSearch();
  const navigate = useNavigate();
  const checked = checkQuery(q);
  const query = checked.kind === "ready" ? checked.query : null;
  const answer = useCatalogue(query, kind);

  return (
    <section className="discover" aria-labelledby="discover-heading">
      <header className="page-heading">
        <PageHeading id="discover-heading">Find</PageHeading>
        <p className="lede">Search by title or author to find a book on your shelf or request something new.</p>
      </header>
      <FindTabs />
      <SearchForm
        source={`${kind}:${q ?? ""}`}
        initial={query ?? q ?? ""}
        kind={kind}
        problem={checked.kind === "too_long" || checked.kind === "invalid" ? checked.kind : null}
        onSearch={(text, chosen) => void navigate({ to: "/find", search: chosen === "all" ? { q: text } : { q: text, kind: chosen } })}
      />
      {query !== null ? <LibraryMatches query={query} kind={kind} /> : null}
      <p className="result-count" role="status">
        {query === null ? "" : answer.isFetching ? `Searching for “${query}”…` : answer.data ? countText(answer.data) : answer.isError ? `The search for “${query}” did not finish.` : ""}
      </p>
      {query !== null && answer.isPending ? <Loading label="Searching the catalogue…" /> : null}
      {answer.isError ? <SearchFailure error={answer.error} onRetry={() => void answer.refetch()} /> : null}
      {answer.data && answer.data.unavailable.length > 0 ? (
        <p className="notice" role="note">
          {answer.data.unavailable.join(", ")} could not be reached, so these results may be incomplete.{" "}
          <button type="button" className="button button--subtle" aria-disabled={answer.isFetching ? true : undefined} onClick={() => (answer.isFetching ? undefined : void answer.refetch())}>
            {answer.isFetching ? "Searching…" : "Search again"}
          </button>
        </p>
      ) : null}
      {answer.data ? (
        <section aria-labelledby="catalogue-results-heading">
          <h2 id="catalogue-results-heading">From the catalogue</h2>
          <Results answer={answer.data} kind={kind} current={!answer.isFetching && !answer.isError} />
        </section>
      ) : null}
      {query === null ? (
        <>
          <Shelves />
          <YourRequests />
        </>
      ) : null}
    </section>
  );
}

function LibraryMatches({ query, kind }: { query: string; kind: CatalogueKind }) {
  const filters = { q: query };
  const library = useLibrary(filters);
  const matches = library.data?.pages.flatMap((page) => page.items).filter((book) => kind === "all" || book.content_kind === kind) ?? [];
  if (matches.length === 0) return null;

  return (
    <section className="shelf" aria-labelledby="find-library-heading">
      <h2 id="find-library-heading">On your shelf</h2>
      <ul className="book-grid">
        {matches.slice(0, 4).map((book) => <li key={book.id}><PublicationCard publication={book} /></li>)}
      </ul>
      {matches.length > 4 || library.hasNextPage ? <Link to="/library" search={filters}>See all library matches</Link> : null}
    </section>
  );
}

function countText(answer: CatalogueAnswer): string {
  if (answer.providers.length === 0) return "No catalogue is switched on for this server.";
  const count = answer.items.length;
  return count === 0 ? `No results for “${answer.query}”.` : `${count} ${count === 1 ? "result" : "results"} for “${answer.query}” from ${answer.providers.join(", ")}.`;
}

const KIND_CHOICES: readonly { value: CatalogueKind; label: string }[] = [
  { value: "all", label: "Everything" },
  { value: "book", label: "Books" },
  { value: "graphic", label: "Comics and manga" },
];

function SearchForm({ source, initial, kind, problem, onSearch }: { source: string; initial: string; kind: CatalogueKind; problem: "too_long" | "invalid" | null; onSearch: (query: string, kind: CatalogueKind) => void }) {
  const [text, setText] = useState(initial);
  const [chosen, setChosen] = useState(kind);
  const [shown, setShown] = useState(source);
  const [blank, setBlank] = useState(false);
  if (shown !== source) {
    setShown(source);
    setText(initial);
    setChosen(kind);
    setBlank(false);
  }
  const inputId = useId();
  const errorId = useId();
  const kindName = useId();
  const message = blank ? "Type a title or an author first." : problem === "too_long" ? `Use ${MAX_QUERY_CHARACTERS} characters or fewer.` : problem === "invalid" ? "Use letters, numbers and punctuation only." : null;
  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    const trimmed = text.trim();
    if (trimmed === "") {
      setBlank(true);
      return;
    }
    setBlank(false);
    onSearch(trimmed, chosen);
  };
  return (
    <search className="discover-search">
      <form className="search" onSubmit={submit} noValidate>
        <label htmlFor={inputId}>Title or author</label>
        <div className="search-row">
          <input
            id={inputId}
            type="search"
            name="q"
            value={text}
            maxLength={MAX_QUERY_CHARACTERS}
            enterKeyHint="search"
            autoComplete="off"
            spellCheck={false}
            aria-describedby={message ? errorId : undefined}
            aria-invalid={message ? true : undefined}
            onChange={(event) => {
              setText(event.target.value);
              if (blank) setBlank(false);
            }}
          />
          <button type="submit" className="button button--primary">
            Search
          </button>
        </div>
        {message ? (
          <p id={errorId} className="field-error">
            <span aria-hidden="true">⚠ </span>
            {message}
          </p>
        ) : null}
        <fieldset className="type-filter">
          <legend>Search for</legend>
          {KIND_CHOICES.map((choice) => (
            <label key={choice.value} className="pill">
              <input type="radio" name={kindName} value={choice.value} checked={chosen === choice.value} onChange={() => setChosen(choice.value)} />
              <span>{choice.label}</span>
            </label>
          ))}
        </fieldset>
      </form>
    </search>
  );
}

function SearchFailure({ error, onRetry }: { error: unknown; onRetry: () => void }) {
  const code = error instanceof ApiError ? error.code : null;
  if (failureKind(error) === "invalid") {
    return (
      <EmptyState title="That search was not accepted">
        <p>Use a title or an author of up to {MAX_QUERY_CHARACTERS} characters, without line breaks or tabs.</p>
      </EmptyState>
    );
  }
  if (code === "search_unavailable" || code === "search_failed") {
    return (
      <div className="state state--error" role="alert">
        <h2>{code === "search_unavailable" ? "The catalogue could not be reached" : "The catalogue's answer could not be used"}</h2>
        <p>Try again in a moment. Your library is not affected.</p>
        <div className="state-actions">
          <button type="button" className="button" onClick={onRetry}>
            Try again
          </button>
        </div>
      </div>
    );
  }
  return <ErrorPanel error={error} onRetry={onRetry} />;
}

const KIND_NOUNS: Record<CatalogueKind, string> = { all: "books or comics", book: "books", graphic: "comics and manga" };

function Results({ answer, kind, current }: { answer: CatalogueAnswer; kind: CatalogueKind; current: boolean }) {
  if (answer.providers.length === 0) {
    return (
      <EmptyState title="No catalogue is switched on">
        <p>This server has no metadata source turned on for {KIND_NOUNS[kind]}, so there is nothing to search. An administrator can turn one on in Shelfarr's settings.</p>
      </EmptyState>
    );
  }
  if (answer.items.length === 0) {
    return (
      <EmptyState title={`Nothing found for “${answer.query}”`}>
        <p>Check the spelling, or try fewer words, only the title, or only the author's surname.</p>
      </EmptyState>
    );
  }
  return (
    <ol className="discover-list">
      {answer.items.map((item) => (
        <li key={`${item.book.source}:${item.book.id}`}>
          <CatalogueResult item={item} search={bookSearch(item, answer.query, kind)} options={(item.content_kind === "graphic" ? answer.graphic_request_options : answer.request_options) ?? null} current={current} />
        </li>
      ))}
    </ol>
  );
}

function bookSearch(item: CatalogueItem, query: string, kind: CatalogueKind): BookSearch {
  return { q: query, ...(kind === "all" ? {} : { kind }), ...(item.book.metadata ? { metadata: item.book.metadata } : {}), ...(item.content_kind ? { content_kind: item.content_kind } : {}) };
}

export function CatalogueResult({ item, search, options, current, meta }: { item: CatalogueItem; search: BookSearch; options: RequestOptions | null; current: boolean; meta?: string | null }) {
  const titleId = useId();
  const owned = item.formats.some((format) => format.state === "in_library");
  const graphic = item.content_kind === "graphic";
  return (
    <article className={owned ? "discover-result discover-result--owned" : "discover-result"} aria-labelledby={titleId}>
      <Cover publication={{ title: item.title, author: item.author, book_type: "ebook", cover: item.cover }} />
      <div className="discover-copy">
        <h3 id={titleId}>
          <Link
            to="/books/$source/$sourceId"
            params={{ source: item.book.source, sourceId: item.book.id }}
            search={search}
          >
            {item.title}
          </Link>
        </h3>
        <p className="book-author">{item.author ?? (graphic ? "Creators not listed" : "Author not listed")}</p>
        <p className="discover-meta">{[graphic ? "Comic" : null, item.series && item.series !== item.title ? `Part of ${item.series}` : null, meta ?? (item.year !== null ? `First published ${item.year}` : null), `From ${item.source_name}`].filter(Boolean).join(" · ")}</p>
        <ul className="discover-formats" aria-label="On this server">
          {item.formats.map((format) => (
            <li key={format.book_type} className={`format-chip format-chip--${format.state}`}>
              {FORMAT_NAMES[format.book_type]}: {STATE_TEXT[format.state]}
            </li>
          ))}
        </ul>
        {options ? <ResultRequest item={item} search={search} options={options} current={current} /> : null}
      </div>
    </article>
  );
}

function ResultRequest({ item, search, options, current }: { item: CatalogueItem; search: BookSearch; options: RequestOptions; current: boolean }) {
  const request = useRequestBook({ source: item.book.source, id: item.book.id, metadata: item.book.metadata ?? undefined, contentKind: item.content_kind });
  const [extras, setExtras] = useState(NO_EXTRAS);
  const done = useRef<HTMLParagraphElement>(null);
  const formats = item.formats;
  const busy = request.isPending || !current;
  const succeeded = request.isSuccess;
  useEffect(() => {
    if (succeeded) done.current?.focus();
  }, [succeeded]);
  const send = (format: RequestFormat) => {
    if (busy) return;
    request.mutate(choiceFor(format, extras, options), { onSuccess: () => setExtras((current) => ({ ...current, notes: "" })) });
  };
  if (!formats.some((format) => offered(format, options)) && request.isIdle) return null;
  return (
    <div className="result-request">
      {request.isSuccess ? (
        <p ref={done} tabIndex={-1} className="result-request-done">
          {outcomeSentence(request.data.results, request.data.book.formats)}{" "}
          <Link to="/books/$source/$sourceId" params={{ source: item.book.source, sourceId: item.book.id }} search={search}>
            Follow it on its page<span className="sr-only">: {item.title}</span>
          </Link>
        </p>
      ) : null}
      <RequestFormatForm formats={formats} options={options} title={item.title} busy={busy} pending={request.isPending} failed={request.isError} onRequest={send}>
        {offersLanguage(options) ? <RequestExtrasFields options={options} extras={extras} onChange={setExtras} disabled={request.isPending} /> : null}
      </RequestFormatForm>
      {request.isError ? (
        <p className="field-error" role="alert">
          {actionFailure(request.error, "The request could not be made. Nothing was changed.")}
        </p>
      ) : null}
      {request.isSuccess ? <RejectedFormats results={request.data.results} /> : null}
    </div>
  );
}
