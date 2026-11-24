import { getRouteApi, Link, Navigate, useNavigate } from "@tanstack/react-router";
import { useId } from "react";
import { EmptyState, Loading } from "../components/States";
import { usePageTitle } from "../title";
import { BookResults, BrowseFrame, FollowButton, HardcoverProblem, NameSearch, Pager } from "./BrowseParts";
import type { AuthorSummary, ListSummary } from "./contract";
import { useAuthor, useAuthors, useList, useLists } from "./queries";

const listsRoute = getRouteApi("/find/lists");
const listRoute = getRouteApi("/find/lists/$listId");
const authorsRoute = getRouteApi("/find/authors");
const authorRoute = getRouteApi("/find/authors/$authorId");

function plural(count: number, word: string): string {
  return `${count} ${count === 1 ? word : `${word}s`}`;
}

function OnHardcover({ url, subject }: { url: string | null; subject: string }) {
  if (!url) return null;
  return (
    <a href={url} target="_blank" rel="noopener noreferrer">
      View on Hardcover<span className="sr-only"> {subject} (opens in a new tab)</span>
    </a>
  );
}

export function ListsPage() {
  const { q, page } = listsRoute.useSearch();
  const navigate = useNavigate();
  const lists = useLists(q, page);
  usePageTitle(q ? `Lists: ${q}` : "Lists");
  return (
    <BrowseFrame eyebrow="Find books" title="Lists" lede="Browse public Hardcover lists, request books from them, or follow a list so books added later can be requested too.">
      <NameSearch label="Search public lists" hint="What you type is sent to Hardcover when you press Search." initial={q ?? ""} onSearch={(text) => void navigate({ to: "/find/lists", search: text ? { q: text } : {} })} />
      <h2 className="browse-subheading">{q ? `Lists matching “${q}”` : "Popular public lists"}</h2>
      {lists.isPending ? <Loading label="Loading lists from Hardcover…" /> : null}
      {lists.isError ? <HardcoverProblem error={lists.error} onRetry={() => void lists.refetch()} /> : null}
      {lists.data ? (
        lists.data.lists.length === 0 ? (
          <EmptyState title="No lists found">
            <p>Try fewer words, or a broader topic.</p>
          </EmptyState>
        ) : (
          <>
            <ul className="browse-cards">
              {lists.data.lists.map((list) => (
                <li key={list.id}>
                  <ListCard list={list} />
                </li>
              ))}
            </ul>
            <Pager page={lists.data.page} hasMore={lists.data.has_more} onPage={(next) => void navigate({ to: "/find/lists", search: { ...(q ? { q } : {}), page: String(next) } })} />
          </>
        )
      ) : null}
    </BrowseFrame>
  );
}

function listMeta(list: ListSummary): string {
  return [list.owner ? `by @${list.owner}` : null, plural(list.books, "book"), list.likes > 0 ? plural(list.likes, "like") : null].filter(Boolean).join(" · ");
}

function ListCard({ list }: { list: ListSummary }) {
  const titleId = useId();
  return (
    <article className="browse-card" aria-labelledby={titleId}>
      <h3 id={titleId}>
        <Link to="/find/lists/$listId" params={{ listId: list.id }}>
          {list.name}
        </Link>
      </h3>
      <p className="muted">{listMeta(list)}</p>
      {list.description ? <p className="browse-card-text">{list.description}</p> : null}
    </article>
  );
}

export function ListPage() {
  const { listId } = listRoute.useParams();
  const { page } = listRoute.useSearch();
  const navigate = useNavigate();
  const answer = useList(listId, page);
  usePageTitle(answer.data?.list.name ?? "Hardcover list");
  const back = (
    <Link to="/find/lists" className="button">
      Back to lists
    </Link>
  );
  return (
    <BrowseFrame eyebrow="Hardcover list" title={answer.data?.list.name ?? "Hardcover list"} lede={answer.data ? listMeta(answer.data.list) : "Loading the list…"}>
      {answer.isPending ? <Loading label="Loading the list from Hardcover…" /> : null}
      {answer.isError ? <HardcoverProblem error={answer.error} onRetry={() => void answer.refetch()} back={back} /> : null}
      {answer.data ? (
        <>
          <div className="browse-summary">
            {answer.data.list.description ? <p>{answer.data.list.description}</p> : null}
            <div className="form-actions">
              <FollowButton kind="list" targetId={answer.data.list.id} following={answer.data.following} label="Preview and follow list" subject={answer.data.list.name} />
              <OnHardcover url={answer.data.list.hardcover_url} subject={answer.data.list.name} />
            </div>
            <p className="muted">Following lets you choose which books to request now, then optionally request books added to the list later. Nothing is requested until you confirm.</p>
          </div>
          <BookResults items={answer.data.items} options={answer.data.request_options} current={!answer.isFetching} empty="This list has no books Shelfarr can show." />
          <Pager page={answer.data.page} hasMore={answer.data.has_more} onPage={(next) => void navigate({ to: "/find/lists/$listId", params: { listId }, search: { page: String(next) } })} />
        </>
      ) : null}
    </BrowseFrame>
  );
}

export function AuthorsPage() {
  const { q, page } = authorsRoute.useSearch();
  const navigate = useNavigate();
  const authors = useAuthors(q, page);
  usePageTitle(q ? `Authors: ${q}` : "Authors");
  return (
    <BrowseFrame eyebrow="Find books" title="Authors" lede="Find an author to see the books they wrote, request them, and follow new releases.">
      <NameSearch label="Search authors by name" hint="What you type is sent to Hardcover when you press Search." initial={q ?? ""} onSearch={(text) => void navigate({ to: "/find/authors", search: text ? { q: text } : {} })} />
      {q === undefined ? (
        <EmptyState title="Find an author">
          <p>Shelfarr lists only books they wrote: editor, translator and narrator credits are left out.</p>
        </EmptyState>
      ) : null}
      {q !== undefined && authors.isPending ? <Loading label="Searching Hardcover for authors…" /> : null}
      {authors.isError ? <HardcoverProblem error={authors.error} onRetry={() => void authors.refetch()} /> : null}
      {authors.data ? (
        authors.data.authors.length === 0 ? (
          <EmptyState title="No authors found">
            <p>Check the spelling, or try only the surname.</p>
          </EmptyState>
        ) : (
          <>
            <ul className="browse-cards">
              {authors.data.authors.map((author) => (
                <li key={author.id}>
                  <AuthorCard author={author} />
                </li>
              ))}
            </ul>
            <Pager page={authors.data.page} hasMore={authors.data.has_more} onPage={(next) => void navigate({ to: "/find/authors", search: { ...(q ? { q } : {}), page: String(next) } })} />
          </>
        )
      ) : null}
    </BrowseFrame>
  );
}

function Portrait({ author }: { author: AuthorSummary }) {
  return author.image ? (
    <img className="browse-portrait" src={author.image} alt="" loading="lazy" referrerPolicy="no-referrer" />
  ) : (
    <span className="browse-portrait browse-portrait--initial" aria-hidden="true">
      {author.name.slice(0, 1)}
    </span>
  );
}

function AuthorCard({ author }: { author: AuthorSummary }) {
  const titleId = useId();
  return (
    <article className="browse-card browse-card--author" aria-labelledby={titleId}>
      <Portrait author={author} />
      <h3 id={titleId}>
        <Link to="/find/authors/$authorId" params={{ authorId: author.id }}>
          {author.name}
        </Link>
      </h3>
      <div className="browse-card-text">
        {author.books !== null ? <p className="muted">{plural(author.books, "book")} on Hardcover</p> : null}
        {author.top_titles.length > 0 ? <p>{author.top_titles.join(" · ")}</p> : null}
      </div>
    </article>
  );
}

export function AuthorPage() {
  const { authorId } = authorRoute.useParams();
  const answer = useAuthor(authorId);
  const data = answer.data;
  const author = data && "author" in data ? data : null;
  usePageTitle(author?.author.name ?? "Author");
  if (data && "moved_to" in data) return <Navigate to="/find/authors/$authorId" params={{ authorId: data.moved_to }} replace />;
  const back = (
    <Link to="/find/authors" className="button">
      Back to authors
    </Link>
  );
  return (
    <BrowseFrame eyebrow="Author" title={author?.author.name ?? "Author"} lede={author ? `${plural(author.items.length, "book")} written by ${author.author.name}` : "Loading the author…"}>
      {answer.isPending ? <Loading label="Loading the author from Hardcover…" /> : null}
      {answer.isError ? <HardcoverProblem error={answer.error} onRetry={() => void answer.refetch()} back={back} /> : null}
      {author ? (
        <>
          <div className="browse-summary browse-summary--author">
            <Portrait author={author.author} />
            <div className="browse-summary-text">
              {author.author.bio ? <p className="browse-bio">{author.author.bio}</p> : null}
              <div className="form-actions">
                <FollowButton kind="author" targetId={author.author.id} following={author.following} label="Follow author" subject={author.author.name} />
                <OnHardcover url={author.author.hardcover_url} subject={author.author.name} />
              </div>
              <p className="muted">Following lets you pick books from the backlist to request now, and can request new releases when they come out.</p>
              {author.hidden.length > 0 ? (
                <details className="browse-hidden">
                  <summary>Hidden: {plural(author.hidden.reduce((sum, entry) => sum + entry.count, 0), "record")}</summary>
                  <ul>
                    {author.hidden.map((entry) => (
                      <li key={entry.reason}>
                        {entry.count} {entry.reason}
                      </li>
                    ))}
                  </ul>
                </details>
              ) : null}
              {author.truncated ? <p className="notice">This author has many Hardcover records; only the newest and upcoming ones are shown here. Following the author also works through the older books over time.</p> : null}
            </div>
          </div>
          <BookResults items={author.items} options={author.request_options} current={!answer.isFetching} empty="Hardcover has no books credited to this author as a writer." />
        </>
      ) : null}
    </BrowseFrame>
  );
}
