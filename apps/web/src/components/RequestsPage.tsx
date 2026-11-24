import { getRouteApi, Link, useNavigate } from "@tanstack/react-router";
import { useId, useState, type FormEvent } from "react";
import { MAX_REQUEST_QUERY, type RequestFilters, type RequestLibraryMatch, type RequestList, type RequestSummary } from "../contract";
import { useRequests, useSession } from "../queries";
import { useServices } from "../services";
import { usePageTitle } from "../title";
import { Cover } from "./Cover";
import { FindTabs } from "./FindRequests";
import { PageHeading } from "./PageHeading";
import { BulkActions, rowName, selectable } from "./RequestBulk";
import { coverOf, StatusBadges, Time } from "./requestText";
import { EmptyState, ErrorPanel, Loading } from "./States";

const routeApi = getRouteApi("/requests");

type FilterKey = "all" | "attention" | "active" | "awaiting_purchase" | "completed" | "not_found" | "failed";

const FILTERS: { key: FilterKey; label: string; count?: "attention" | "active" }[] = [
  { key: "all", label: "All" },
  { key: "attention", label: "Need Attention", count: "attention" },
  { key: "active", label: "Active", count: "active" },
  { key: "awaiting_purchase", label: "Store Offers" },
  { key: "completed", label: "Completed" },
  { key: "not_found", label: "Not Found" },
  { key: "failed", label: "Cancelled" },
];

export function trimQuery(raw: string | undefined): string | undefined {
  const trimmed = (raw ?? "").replace(/^[ \t\n\v\f\r\0]+|[ \t\n\v\f\r\0]+$/g, "");
  if (trimmed === "") return undefined;
  return [...trimmed].slice(0, MAX_REQUEST_QUERY).join("");
}

function currentFilter(filters: RequestFilters): string {
  if (filters.attention === "true") return "attention";
  return filters.status ?? "all";
}

function keep(filters: RequestFilters, changes: { q?: string | undefined; page?: number }): RequestFilters {
  const next: RequestFilters = {};
  if (filters.status) next.status = filters.status;
  if (filters.attention) next.attention = filters.attention;
  const q = "q" in changes ? changes.q : filters.q;
  if (q) next.q = q;
  if (changes.page && changes.page > 1) next.page = String(changes.page);
  return next;
}

function searchFor(key: FilterKey, q: string | undefined): RequestFilters {
  const next: RequestFilters = {};
  if (q) next.q = q;
  if (key === "attention") next.attention = "true";
  else if (key !== "all") next.status = key;
  return next;
}

export function RequestsPage() {
  const raw = routeApi.useSearch();
  const filters: RequestFilters = { ...raw };
  const q = trimQuery(raw.q);
  if (q) filters.q = q;
  else delete filters.q;
  const navigate = useNavigate();
  const { mode } = useServices();
  const session = useSession();
  const list = useRequests(filters);
  const current = list.isError ? undefined : list.data;
  const everyone = current ? current.scope === "all" : Boolean(session.data?.admin);
  const heading = everyone ? "All Requests" : "My Requests";
  usePageTitle(q ? `Requests: ${q}` : heading);
  const key = currentFilter(filters);

  const search = (text: string | undefined) => {
    void navigate({ to: "/requests", search: keep(filters, { q: text }) });
  };

  return (
    <section className="requests" aria-labelledby="requests-heading">
      <header className="page-heading">
        <p className="eyebrow">Requests</p>
        <PageHeading id="requests-heading">{heading}</PageHeading>
        <p className="lede">
          {everyone ? "Every request on this server" : "The books and audiobooks you asked this server for"}, and where each one has got to.{mode === "go" ? " You can’t cancel or retry a request from this page." : " Open one to see its progress or change it."}
        </p>
      </header>
      <FindTabs />

      <nav className="request-filters" aria-label="Request filters">
        <ul>
          {FILTERS.map((filter) => {
            const count = filter.count && current ? current.counts[filter.count] : 0;
            return (
              <li key={filter.key}>
                <Link
                  to="/requests"
                  search={searchFor(filter.key, q)}
                  className={`filter-link${filter.key === "attention" && count > 0 ? " filter-link--alert" : ""}`}
                  aria-current={filter.key === key ? "page" : undefined}
                  activeOptions={{ exact: true, includeSearch: true }}
                  activeProps={{}}
                >
                  {filter.label}
                  {count > 0 ? <> <span className="filter-count">{count}</span></> : null}
                </Link>
              </li>
            );
          })}
        </ul>
      </nav>

      <RequestSearch key={q ?? ""} query={q} onSearch={search} />

      <ListStatus list={current} pending={list.isPending && !session.isError} failed={list.isError || (session.isError && !session.data)} />

      {session.isError && !session.data ? <ErrorPanel error={session.error} onRetry={() => void session.refetch()} /> : list.isPending ? <Loading label="Loading requests…" /> : null}
      {list.isError ? <ErrorPanel error={list.error} onRetry={() => void list.refetch()} /> : null}
      {current ? <Results key={`${key}|${q ?? ""}|${filters.page ?? "1"}`} list={current} filters={filters} filter={key} /> : null}
    </section>
  );
}

function RequestSearch({ query, onSearch }: { query: string | undefined; onSearch: (text: string | undefined) => void }) {
  const [text, setText] = useState(query ?? "");
  const inputId = useId();
  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    onSearch(trimQuery(text));
  };
  return (
    <search className="request-search">
      <form className="search" onSubmit={submit}>
        <label htmlFor={inputId}>Search requests by title or author</label>
        <div className="search-row">
          <input
            id={inputId}
            type="search"
            name="q"
            value={text}
            enterKeyHint="search"
            autoComplete="off"
            autoCorrect="off"
            autoCapitalize="none"
            spellCheck={false}
            onChange={(event) => setText(event.target.value)}
          />
          <button type="submit" className="button">
            Search
          </button>
          {query ? (
            <button type="button" className="button button--subtle" onClick={() => onSearch(undefined)}>
              Clear
            </button>
          ) : null}
        </div>
      </form>
    </search>
  );
}

function ListStatus({ list, pending, failed }: { list: RequestList | undefined; pending: boolean; failed: boolean }) {
  let text = "";
  if (pending) text = "Loading requests…";
  else if (failed) text = "The requests could not be loaded.";
  else if (list) text = `${list.total} ${list.total === 1 ? "request" : "requests"}${list.total_pages > 1 ? ` · Page ${list.page} of ${list.total_pages}` : ""}`;
  return (
    <p className="result-count" role="status">
      {text}
    </p>
  );
}

function Results({ list, filters, filter }: { list: RequestList; filters: RequestFilters; filter: string }) {
  const [selected, setSelected] = useState<ReadonlySet<string>>(() => new Set());
  const choosable = list.bulk ? list.items.filter(selectable) : [];
  const rows = choosable.filter((request) => selected.has(request.id));
  const choose = (id: string, on: boolean) =>
    setSelected((previous) => {
      const next = new Set(previous);
      if (on) next.add(id);
      else next.delete(id);
      return next;
    });
  const bulk = list.bulk ? <BulkActions offer={list.bulk} rows={rows} choosable={choosable} query={filters.q} onSelectAll={(all) => setSelected(new Set(all ? choosable.map((request) => request.id) : []))} onFinished={() => setSelected(new Set())} /> : null;
  return (
    <>
      {bulk}
      {list.items.length === 0 ? <Empty filters={filters} filter={filter} /> : <Rows list={list} filters={filters} selected={selected} choose={choose} />}
    </>
  );
}

function Rows({ list, filters, selected, choose }: { list: RequestList; filters: RequestFilters; selected: ReadonlySet<string>; choose: (id: string, on: boolean) => void }) {
  const others = (page: number) => keep(filters, { page });
  return (
    <section className="request-results" aria-labelledby="request-results-heading">
      <h2 id="request-results-heading" className="sr-only">
        Requests on this page
      </h2>
      <ol className="request-list">
        {list.items.map((request) => (
          <li key={request.id}>
            <RequestCard request={request} selection={list.bulk && selectable(request) ? { checked: selected.has(request.id), onChange: (on) => choose(request.id, on) } : undefined} />
          </li>
        ))}
      </ol>
      {list.total_pages > 1 ? (
        <nav className="pagination" aria-label="Request pages">
          <p>
            {list.total} {list.total === 1 ? "request" : "requests"} · Page {list.page} of {list.total_pages}
          </p>
          <div className="pagination-links">
            {list.page > 1 ? (
              <Link to="/requests" search={others(list.page - 1)} className="button" rel="prev">
                Previous<span className="sr-only"> page</span>
              </Link>
            ) : null}
            {list.page < list.total_pages ? (
              <Link to="/requests" search={others(list.page + 1)} className="button" rel="next">
                Next<span className="sr-only"> page</span>
              </Link>
            ) : null}
          </div>
        </nav>
      ) : null}
    </section>
  );
}

function Empty({ filters, filter }: { filters: RequestFilters; filter: string }) {
  const { mode } = useServices();
  if (!filters.q && filter === "all") {
    return (
      <EmptyState title="No requests yet">
        <Link to={mode === "go" ? "/discover" : "/find"} className="button">
          Find books
        </Link>
      </EmptyState>
    );
  }
  const title = filters.q ? "No matching requests" : filter === "attention" ? "No requests need attention" : "No matching requests";
  const body = filters.q ? `No requests match “${filters.q}”.` : filter === "attention" ? "All requests are processing normally." : "No requests match your current filter.";
  return (
    <EmptyState title={title}>
      <p>{body}</p>
      <Link to="/requests" search={{}} className="button">
        View All Requests
      </Link>
    </EmptyState>
  );
}

type Selection = { checked: boolean; onChange: (on: boolean) => void };

function RequestCard({ request, selection }: { request: RequestSummary; selection: Selection | undefined }) {
  const titleId = useId();
  const selectId = useId();
  const available = request.library?.state === "available" ? request.library.publication_id : null;
  return (
    <article className={`request-card${selection ? " request-card--selectable" : ""}`} aria-labelledby={titleId}>
      {selection ? (
        <span className="request-select">
          <input id={selectId} type="checkbox" checked={selection.checked} onChange={(event) => selection.onChange(event.currentTarget.checked)} />
          <label htmlFor={selectId}>
            <span className="sr-only">Select {rowName(request.title, request.book_type)}</span>
          </label>
        </span>
      ) : null}
      <Cover publication={coverOf(request)} />
      <div className="request-copy">
        <h3 id={titleId}>
          {request.status === "completed" && request.book_page ? (
            <>
              <Link to="/books/$source/$sourceId" params={{ source: request.book_page.source, sourceId: request.book_page.id }} className="request-link">
                {request.title}
              </Link>{" "}
              <Link to="/requests/$requestId" params={{ requestId: request.id }} className="request-detail-link">
                Request details<span className="sr-only"> for {request.title}</span>
              </Link>
            </>
          ) : (
            <Link to="/requests/$requestId" params={{ requestId: request.id }} className="request-link">
              {request.title}
            </Link>
          )}
        </h3>
        {request.author ? <p className="book-author">{request.author}</p> : null}
        <StatusBadges request={request} />
        {request.library_match ? <LibraryMatch match={request.library_match} /> : null}
        {request.status === "downloading" && request.download_percent !== null ? (
          <p className="request-progress">
            <progress max={100} value={request.download_percent} aria-label={`Download progress for ${request.title}`} />
            <span>{request.download_percent}%</span>
          </p>
        ) : null}
        <p className="request-meta">
          {request.requested_by && !request.requested_by.self ? <span>Requested by {request.requested_by.name || "an account without a name"}</span> : null}
          <span>
            Requested <Time iso={request.created_at} relative />
          </span>
          {request.completed_at ? (
            <span>
              Completed <Time iso={request.completed_at} relative />
            </span>
          ) : null}
        </p>
        {request.library?.state === "unavailable" ? <p className="request-meta">A copy is recorded, but the Library here cannot open it right now.</p> : null}
        {available ? (
          <Link to="/library/$publicationId" params={{ publicationId: available }} className="button button--subtle request-open">
            Open in Library<span className="sr-only"> for {request.title}</span>
          </Link>
        ) : null}
      </div>
    </article>
  );
}

function LibraryMatch({ match }: { match: RequestLibraryMatch }) {
  const likely = match.confidence === "likely";
  return (
    <p className={`library-match library-match--${match.confidence}`}>
      <span aria-hidden="true">{likely ? "✓" : "ⓘ"}</span> {likely ? "In Library" : "Possibly in Library"}
      <span className="library-match-where">
        {likely ? "Found in" : "Possible match in"} {match.library_id}
      </span>
    </p>
  );
}
