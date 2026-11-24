import { getRouteApi, Link, useNavigate } from "@tanstack/react-router";
import { useEffect, useId, useRef, useState, type FormEvent } from "react";
import { failureKind } from "../api/errors";
import { Cover } from "../components/Cover";
import { FORMAT_NAMES, STATE_TEXT } from "../components/formatNames";
import { Time } from "../components/requestText";
import { EmptyState, Loading } from "../components/States";
import { ConfirmAction } from "../devices/kobo/KoboParts";
import { Said, useSay } from "../server/extras";
import { usePageTitle } from "../title";
import type { FollowChange } from "./api";
import { BrowseFrame, FollowButton, followFailure, HardcoverProblem, Pager, plural } from "./BrowseParts";
import type { FollowDetail, FollowingFilter, FollowItem, FollowKind, FollowSummary, ItemChange, ItemState } from "./contract";
import { useFollowChange, useFollowDetail, useFollowing } from "./queries";

const followRoute = getRouteApi("/find/following/$followId");

const KIND_LABELS: Record<FollowKind, string> = { want_to_read: "Want to Read", list: "List", author: "Author" };
const FORMAT_LABELS: Record<string, string> = FORMAT_NAMES;

const ITEM_LABELS: Record<ItemState, string> = {
  known: "Not requested",
  pending: "New",
  queued: "Queued",
  requested: "Requested",
  upcoming: "Upcoming",
  failed: "Failed",
  ignored: "Dismissed",
};

const FILTER_LABELS: Record<FollowingFilter, string> = { all: "All", new: "New", upcoming: "Upcoming", requested: "Requested", attention: "Failed", not_requested: "Not requested" };
const COUNT_LABELS = { pending: "new", upcoming: "upcoming", queued: "queued", requested: "requested", failed: "failed" } as const;
const CHANGE_LABELS: Record<ItemChange, string> = { retry: "Retry", ignore: "Dismiss", restore: "Restore" };
const CHECK_WATCH_MS = 60_000;

function formatList(types: readonly string[]): string {
  const names = types.map((type) => (FORMAT_LABELS[type] ?? type).toLowerCase());
  return names.length <= 1 ? (names[0] ?? "") : `${names.slice(0, -1).join(", ")} and ${names.at(-1)}`;
}

function SyncStatus({ follow }: { follow: FollowSummary }) {
  if (follow.status === "paused") return <>{follow.pause_reason ? `Paused: ${follow.pause_reason}` : "Paused"}</>;
  if (follow.status === "draft") return <>Preview — nothing is requested until you confirm</>;
  if (follow.problem) return <>{follow.problem}</>;
  if (follow.catching_up) return <>Catching up: more changes on Hardcover than one check reads. Continuing shortly.</>;
  if (follow.checked_at) {
    return (
      <>
        Checked <Time iso={follow.checked_at} relative />
      </>
    );
  }
  return <>Waiting for the first check</>;
}

export function FollowingPage() {
  const following = useFollowing();
  usePageTitle("Following");
  const yoursId = useId();
  const followsId = useId();
  const data = following.data;
  return (
    <BrowseFrame eyebrow="Find books" title="Following" lede="Your Hardcover Want to Read shelf, lists and authors you follow. Shelfarr requests what you choose, and can request new additions automatically.">
      {following.isPending ? <Loading label="Loading what you follow…" /> : null}
      {following.isError ? <HardcoverProblem error={following.error} onRetry={() => void following.refetch()} /> : null}
      {data ? (
        <>
          <section className="browse-section" aria-labelledby={yoursId}>
            <h2 id={yoursId}>Your Hardcover</h2>
            {data.yours ? (
              <>
                <p className="muted">Preview your Want to Read shelf or one of your lists, pick what to request, and choose whether new additions are requested automatically.</p>
                <ul className="browse-cards">
                  <li>
                    <article className="browse-card" aria-label="Want to Read">
                      <h3>Want to Read</h3>
                      <p className="muted">Your Hardcover shelf{data.connection.username ? ` (@${data.connection.username})` : ""}</p>
                      <footer>
                        <FollowButton kind="want_to_read" targetId={null} following={data.yours.want_to_read.following} label="Preview" subject="Want to Read" />
                      </footer>
                    </article>
                  </li>
                  {data.yours.lists.map((list) => (
                    <li key={list.id}>
                      <article className="browse-card" aria-label={list.name}>
                        <h3>{list.name}</h3>
                        <p className="muted">{[plural(list.books, "book"), list.public === null ? null : list.public ? "Public" : "Private"].filter(Boolean).join(" · ")}</p>
                        <footer>
                          <FollowButton kind="list" targetId={list.id} following={list.following} label="Preview" subject={list.name} />
                        </footer>
                      </article>
                    </li>
                  ))}
                </ul>
                {data.yours.problem ? (
                  <p className="notice" role="status">
                    {data.yours.problem === "rate_limited" ? "Hardcover's rate limit was reached; your lists will load again shortly." : "Your Hardcover lists could not be loaded right now."}
                  </p>
                ) : null}
              </>
            ) : (
              <div className="browse-summary">
                <p>
                  {data.connection.state === "needs_reconnecting"
                    ? "Your Hardcover account needs reconnecting before Shelfarr can read your shelf and lists."
                    : "Connect your own Hardcover account to follow your Want to Read shelf and your lists."}
                </p>
                <p className="form-actions">
                  <Link to="/account/$section" params={{ section: "connections" }} hash="hardcover" className="button">
                    {data.connection.state === "needs_reconnecting" ? "Reconnect Hardcover" : "Connect Hardcover"}
                  </Link>
                </p>
                {data.catalogue ? (
                  <p className="muted">
                    You can still follow public lists and authors from <Link to="/find/lists">Lists</Link> and <Link to="/find/authors">Authors</Link>.
                  </p>
                ) : null}
              </div>
            )}
          </section>
          <section className="browse-section" aria-labelledby={followsId}>
            <h2 id={followsId}>Following</h2>
            {data.subscriptions.length === 0 ? (
              <EmptyState title="You are not following anything yet">
                <p>Preview your Want to Read shelf above, or find a public list or an author to follow.</p>
              </EmptyState>
            ) : (
              <ul className="follow-list">
                {data.subscriptions.map((follow) => (
                  <li key={follow.id} className="follow-row">
                    <p className="follow-row-title">
                      <span className="badge">{KIND_LABELS[follow.kind]}</span>
                      <Link to="/find/following/$followId" params={{ followId: follow.id }}>
                        {follow.title}
                      </Link>
                      {follow.automatic && follow.status === "active" ? <span className="badge badge--completed">Auto-request on</span> : null}
                    </p>
                    <p className="muted">
                      <SyncStatus follow={follow} />
                    </p>
                    <ul className="request-badges" aria-label="Books">
                      {(Object.keys(COUNT_LABELS) as (keyof typeof COUNT_LABELS)[])
                        .filter((state) => follow.counts[state] > 0)
                        .map((state) => (
                          <li key={state} className={`badge follow-state follow-state--${state}`}>
                            {follow.counts[state]} {COUNT_LABELS[state]}
                          </li>
                        ))}
                    </ul>
                  </li>
                ))}
              </ul>
            )}
          </section>
        </>
      ) : null}
    </BrowseFrame>
  );
}

export function FollowPage() {
  const { followId } = followRoute.useParams();
  const { filter, page } = followRoute.useSearch();
  const [watchUntil, setWatchUntil] = useState(0);
  const detail = useFollowDetail(followId, filter, page, watchUntil);
  const data = detail.isError ? undefined : detail.data;
  usePageTitle(data?.subscription.title ?? "Following");
  const gone = detail.isError && failureKind(detail.error) === "not_found";
  return (
    <BrowseFrame
      eyebrow={data ? `${KIND_LABELS[data.subscription.kind]}${data.subscription.status === "draft" ? " · Preview" : ""}` : "Following"}
      title={data?.subscription.title ?? "Following"}
      lede={data ? <SyncStatus follow={data.subscription} /> : "Loading…"}
    >
      {detail.isPending ? <Loading label="Loading this follow…" /> : null}
      {gone ? (
        <EmptyState title="This follow is not here any more">
          <p>It was stopped, or it belongs to another account.</p>
          <Link to="/find/following" className="button">
            Back to Following
          </Link>
        </EmptyState>
      ) : detail.isError ? (
        <HardcoverProblem error={detail.error} onRetry={() => void detail.refetch()} />
      ) : null}
      {data ? <Follow key={followId} detail={data} onChecking={() => setWatchUntil(Date.now() + CHECK_WATCH_MS)} /> : null}
    </BrowseFrame>
  );
}

function Follow({ detail, onChecking }: { detail: FollowDetail; onChecking: () => void }) {
  const follow = detail.subscription;
  const change = useFollowChange(follow.id);
  const navigate = useNavigate();
  const { said, say } = useSay();
  const draft = follow.status === "draft";
  const send = (input: FollowChange, after?: () => void) => {
    if (change.isPending) return;
    change.mutate(input, {
      onSuccess: (answer) => {
        if (answer.notice) say("success", answer.notice);
        if (answer.outcome === "checking") onChecking();
        after?.();
      },
      onError: (error) => say("error", followFailure(error)),
    });
  };
  const stop = () => send({ kind: "stop" }, () => void navigate({ to: "/find/following" }));
  const loading = follow.snapshot === "pending" || follow.snapshot === "loading";
  return (
    <div className="follow">
      <div className="browse-summary">
        {follow.image ? <img className="browse-portrait" src={follow.image} alt="" referrerPolicy="no-referrer" /> : null}
        <div className="browse-summary-text">
          {follow.owner ? <p className="muted">by @{follow.owner}</p> : null}
          {draft ? null : (
            <p className="muted">
              Requests {formatList(follow.book_types)} · {follow.automatic ? "new additions are requested automatically" : "new additions wait for your review"}
            </p>
          )}
          <div className="form-actions">
            <button type="button" className="button" aria-disabled={change.isPending ? true : undefined} onClick={() => send({ kind: "check" })}>
              Check now
            </button>
            {follow.status === "paused" ? (
              <button type="button" className="button button--primary" aria-disabled={change.isPending ? true : undefined} onClick={() => send({ kind: "resume" })}>
                Resume
              </button>
            ) : follow.status === "active" ? (
              <button type="button" className="button" aria-disabled={change.isPending ? true : undefined} onClick={() => send({ kind: "pause" })}>
                Pause
              </button>
            ) : null}
            <ConfirmAction
              label={draft ? "Cancel preview" : "Stop following"}
              question={draft ? "Discard this preview?" : `Stop following ${follow.title}? Requests already created are kept.`}
              confirmLabel={draft ? "Discard" : "Stop following"}
              busy={change.isPending}
              danger
              subject={follow.id}
              onConfirm={stop}
            />
            {follow.hardcover_url ? (
              <a href={follow.hardcover_url} target="_blank" rel="noopener noreferrer">
                View on Hardcover<span className="sr-only"> (opens in a new tab)</span>
              </a>
            ) : null}
          </div>
          <Said said={said} />
        </div>
      </div>
      {loading ? (
        <p className="notice" role="status">
          <span className="spinner" aria-hidden="true" /> Loading entries from Hardcover. This page updates when they arrive.
        </p>
      ) : follow.snapshot === "failed" ? (
        <p className="form-error" role="alert">
          {follow.problem ?? "Hardcover could not be read. Use Check now to try again."}
        </p>
      ) : null}
      {follow.truncated ? (
        <p className="notice">
          {follow.kind === "author"
            ? "This author has more Hardcover records than one check reads. Every check reads the newest and upcoming releases first, so new books are always seen; older books are added a few pages at a time and are never requested automatically."
            : `Only the most recent ${follow.entries_seen} entries were read for the preview. Older entries are treated as already present and are never requested automatically.`}
        </p>
      ) : null}
      {follow.hidden.length > 0 ? (
        <details className="browse-hidden">
          <summary>Hidden from this author: {plural(follow.hidden.reduce((sum, entry) => sum + entry.count, 0), "record")}</summary>
          <ul>
            {follow.hidden.map((entry) => (
              <li key={entry.reason}>
                {entry.count} {entry.reason}
              </li>
            ))}
          </ul>
        </details>
      ) : null}
      {draft ? null : <Settings key={`${follow.book_types.join()}:${follow.automatic}`} detail={detail} busy={change.isPending} onSave={(book_types, automatic) => send({ kind: "settings", book_types, automatic })} />}
      <Books key={`${detail.filter}:${detail.page}:${follow.version}`} detail={detail} busy={change.isPending} send={send} />
    </div>
  );
}

function automaticLabel(kind: FollowKind): string {
  if (kind === "author") return "Request new releases automatically when they come out";
  return `Request books added to this ${kind === "want_to_read" ? "shelf" : "list"} later automatically`;
}

function FormatChoice({ formats, chosen, onChange, legend }: { formats: readonly string[]; chosen: readonly string[]; onChange: (next: string[]) => void; legend: string }) {
  return (
    <fieldset className="follow-formats">
      <legend>{legend}</legend>
      {formats.map((format) => (
        <label key={format} className="follow-check">
          <input type="checkbox" name="book_types" value={format} checked={chosen.includes(format)} onChange={(event) => onChange(event.target.checked ? [...chosen, format] : chosen.filter((entry) => entry !== format))} />
          {FORMAT_LABELS[format] ?? format}
        </label>
      ))}
    </fieldset>
  );
}

function Settings({ detail, busy, onSave }: { detail: FollowDetail; busy: boolean; onSave: (bookTypes: string[], automatic: boolean) => void }) {
  const follow = detail.subscription;
  const [formats, setFormats] = useState<string[]>(follow.book_types);
  const [automatic, setAutomatic] = useState(follow.automatic);
  const hintId = useId();
  const [problem, setProblem] = useState<string | null>(null);
  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (formats.length === 0) return setProblem("Choose at least one format to request.");
    setProblem(null);
    if (!busy) onSave(formats, automatic);
  };
  return (
    <details className="browse-settings">
      <summary>Settings</summary>
      <form onSubmit={submit} noValidate aria-label="Follow settings">
        <FormatChoice formats={detail.formats} chosen={formats} onChange={setFormats} legend="Formats to request" />
        <label className="follow-check">
          <input type="checkbox" name="automatic" checked={automatic} aria-describedby={hintId} onChange={(event) => setAutomatic(event.target.checked)} />
          {automaticLabel(follow.kind)}
        </label>
        <p id={hintId} className="muted">
          Up to {follow.automatic_limit} requests per check across everything you follow, each format counting once; anything beyond that waits for the next check.
        </p>
        {problem ? <p className="field-error">{problem}</p> : null}
        <button type="submit" className="button button--primary" aria-disabled={busy ? true : undefined}>
          Save settings
        </button>
      </form>
    </details>
  );
}

function Books({ detail, busy, send }: { detail: FollowDetail; busy: boolean; send: (input: FollowChange, after?: () => void) => void }) {
  const follow = detail.subscription;
  const draft = follow.status === "draft";
  const navigate = useNavigate();
  const [chosen, setChosen] = useState<ReadonlySet<string>>(new Set());
  const [formats, setFormats] = useState<string[]>(follow.book_types.length > 0 ? follow.book_types : ["ebook"]);
  const [automatic, setAutomatic] = useState(false);
  const [everything, setEverything] = useState<FollowDetail["every_released"] | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const selectable = detail.items.filter((item) => item.selectable);
  const allChosen = selectable.length > 0 && selectable.every((item) => chosen.has(item.id));
  const allBox = useRef<HTMLInputElement>(null);
  useEffect(() => {
    if (allBox.current) allBox.current.indeterminate = chosen.size > 0 && !allChosen;
  }, [allChosen, chosen]);
  const formId = useId();
  const headingId = useId();
  const everyId = useId();
  const itemIds = () => (everything ? [...everything.item_ids] : [...chosen]);
  const takeEverything = (on: boolean) => setEverything(on ? detail.every_released : null);
  const clear = () => {
    setChosen(new Set());
    setEverything(null);
  };
  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (formats.length === 0) return setProblem("Choose at least one format to request.");
    if (!draft && itemIds().length === 0) return setProblem("Select at least one book and one format.");
    setProblem(null);
    if (busy) return;
    send(draft ? { kind: "confirm", book_types: formats, automatic, item_ids: itemIds(), released_only: everything !== null, version: follow.version } : { kind: "request", book_types: formats, item_ids: itemIds(), released_only: everything !== null }, clear);
  };
  const toggle = (id: string, on: boolean) =>
    setChosen((current) => {
      const next = new Set(current);
      if (on) next.add(id);
      else next.delete(id);
      return next;
    });
  const goTo = (next: { filter?: FollowingFilter; page?: string }) => void navigate({ to: "/find/following/$followId", params: { followId: follow.id }, search: next, resetScroll: false });
  const ready = follow.snapshot === "ready";
  return (
    <form id={formId} className="follow-books" onSubmit={submit} noValidate aria-labelledby={headingId}>
      {draft ? (
        <section className="browse-summary follow-confirm" aria-labelledby={headingId}>
          <h2 id={headingId}>Choose what to request</h2>
          <p>Nothing has been requested. Select books below, choose formats, and confirm. Books you don't select are remembered as already present and are never requested automatically.</p>
          <FormatChoice formats={detail.formats} chosen={formats} onChange={setFormats} legend="Formats" />
          <label className="follow-check">
            <input type="checkbox" name="automatic" checked={automatic} onChange={(event) => setAutomatic(event.target.checked)} />
            {automaticLabel(follow.kind)}
          </label>
          <label className="follow-check">
            <input type="checkbox" name="select_all" checked={everything !== null} aria-describedby={everyId} onChange={(event) => takeEverything(event.target.checked)} />
            Request every released book in this preview that is not already in Shelfarr
          </label>
          <EveryReleased id={everyId} chosen={everything} every={detail.every_released} />
          {problem ? <p className="field-error">{problem}</p> : null}
          <p className="form-actions">
            <button type="submit" className="button button--primary" aria-disabled={busy || !ready ? true : undefined} disabled={!ready}>
              Follow and request selected
            </button>
            <span className="muted" role="status">
              {plural(chosen.size, "book")} selected on this page
            </span>
          </p>
        </section>
      ) : (
        <h2 id={headingId} className="browse-subheading">
          Books
        </h2>
      )}
      <nav className="request-filters" aria-label="Filter books">
        <ul>
          {(Object.keys(FILTER_LABELS) as FollowingFilter[])
            .filter((key) => key === "all" || key === detail.filter || detail.counts[key] > 0)
            .map((key) => (
              <li key={key}>
                <Link
                  to="/find/following/$followId"
                  params={{ followId: follow.id }}
                  search={{ filter: key }}
                  resetScroll={false}
                  className="filter-link"
                  aria-current={detail.filter === key ? "page" : undefined}
                  activeProps={{}}
                  activeOptions={{ exact: true, includeSearch: true }}
                >
                  {FILTER_LABELS[key]} <span className="filter-count">{detail.counts[key]}</span>
                </Link>
              </li>
            ))}
        </ul>
      </nav>
      {detail.items.length === 0 ? (
        follow.snapshot === "pending" || follow.snapshot === "loading" ? null : (
          <EmptyState title="No books here">
            <p>{detail.filter === "all" ? `No books found on Hardcover for this ${KIND_LABELS[follow.kind].toLowerCase()}.` : "No books in this view."}</p>
          </EmptyState>
        )
      ) : (
        <>
          <div className="follow-bulk">
            {selectable.length > 0 ? (
              <label className="follow-check">
                <input ref={allBox} type="checkbox" checked={allChosen} onChange={(event) => setChosen(event.target.checked ? new Set(selectable.map((item) => item.id)) : new Set())} />
                Select all on this page
              </label>
            ) : null}
            {draft || (chosen.size === 0 && everything === null) ? null : (
              <div className="follow-request" role="group" aria-label="Request the selected books">
                <FormatChoice formats={detail.formats} chosen={formats} onChange={setFormats} legend="Formats" />
                <label className="follow-check">
                  <input type="checkbox" name="select_all" checked={everything !== null} aria-describedby={everyId} onChange={(event) => takeEverything(event.target.checked)} />
                  Every released book not yet requested
                </label>
                <EveryReleased id={everyId} chosen={everything} every={detail.every_released} />
                {problem ? <p className="field-error">{problem}</p> : null}
                <button type="submit" className="button button--primary" aria-disabled={busy ? true : undefined}>
                  Request selected
                </button>
              </div>
            )}
          </div>
          <ul className="follow-items">
            {detail.items.map((item) => (
              <li key={item.id}>
                <Book item={item} chosen={chosen.has(item.id)} onChoose={(on) => toggle(item.id, on)} busy={busy} onChange={(itemChange) => send({ kind: "item", itemId: item.id, change: itemChange })} />
              </li>
            ))}
          </ul>
          {detail.pages > 1 ? <Pager page={detail.page} pages={detail.pages} hasMore={detail.page < detail.pages} onPage={(next) => goTo({ filter: detail.filter, page: String(next) })} /> : null}
        </>
      )}
    </form>
  );
}

function EveryReleased({ id, chosen, every }: { id: string; chosen: FollowDetail["every_released"] | null; every: FollowDetail["every_released"] }) {
  const shown = chosen ?? every;
  const count = shown.item_ids.length;
  const scope = shown.capped ? `the first ${shown.limit} by when Shelfarr found them` : "across all pages of this follow";
  return (
    <p id={id} className="muted">
      {count === 0 ? "No released book here is waiting to be requested." : `${plural(count, "book")}, ${scope}. Books found after you tick this, or dismissed or postponed since, are not included.`}
    </p>
  );
}

function releaseLine(item: FollowItem): string | null {
  if (item.released) {
    const words = new Intl.DateTimeFormat(undefined, { year: "numeric", month: "long", day: "numeric", timeZone: "UTC" }).format(new Date(`${item.released}T00:00:00Z`));
    return item.unreleased ? `Releases ${words}` : `Released ${words}`;
  }
  return item.year !== null ? String(item.year) : null;
}

function Book({ item, chosen, onChoose, busy, onChange }: { item: FollowItem; chosen: boolean; onChoose: (on: boolean) => void; busy: boolean; onChange: (change: ItemChange) => void }) {
  const boxId = useId();
  const titleId = useId();
  const label = item.state === "upcoming" && item.wanted ? "Upcoming · will request" : ITEM_LABELS[item.state];
  return (
    <article className="follow-item" aria-labelledby={titleId}>
      <span className="follow-item-choice">{item.selectable ? <input id={boxId} type="checkbox" checked={chosen} aria-label={`Select ${item.title}`} onChange={(event) => onChoose(event.target.checked)} /> : null}</span>
      <Cover publication={{ title: item.title, author: item.author, book_type: "ebook", cover: item.cover }} />
      <div className="discover-copy">
        <h3 id={titleId}>
          <Link to="/books/$source/$sourceId" params={{ source: item.book.source, sourceId: item.book.id }} search={item.book.metadata ? { metadata: item.book.metadata } : {}}>
            {item.title}
          </Link>{" "}
          <span className={`badge follow-state follow-state--${item.state}`}>{label}</span>
        </h3>
        <p className="book-author">
          {item.author ?? "Unknown author"}
          {item.series ? ` · ${item.series}${item.series_position ? ` #${item.series_position}` : ""}` : ""}
        </p>
        {releaseLine(item) ? <p className="discover-meta">{releaseLine(item)}</p> : null}
        <ul className="discover-formats" aria-label="On this server">
          {item.formats.map((format) => (
            <li key={format.book_type} className={`format-chip format-chip--${format.state}`}>
              {FORMAT_NAMES[format.book_type]}: {STATE_TEXT[format.state]}
            </li>
          ))}
        </ul>
        {item.problem ? (
          <p className="form-error">
            {item.problem}
            {item.retrying ? " · retrying automatically" : ""}
          </p>
        ) : item.resolution ? (
          <p className="muted">{item.resolution}</p>
        ) : null}
        {item.actions.length > 0 ? (
          <p className="follow-item-actions">
            {item.actions.map((action) => (
              <button key={action} type="button" className="button button--subtle" aria-disabled={busy ? true : undefined} onClick={() => (busy ? undefined : onChange(action))}>
                {CHANGE_LABELS[action]}
                <span className="sr-only"> {item.title}</span>
              </button>
            ))}
          </p>
        ) : null}
      </div>
    </article>
  );
}
