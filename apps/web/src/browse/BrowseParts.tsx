import { Link, Navigate, useNavigate } from "@tanstack/react-router";
import { useId, useState, type FormEvent, type ReactNode } from "react";
import { ApiError, failureKind, unconfirmed } from "../api/errors";
import type { RequestOptions } from "../contract";
import { CatalogueResult } from "../components/CatalogueSearch";
import { FindTabs, useHardcoverBrowse } from "../components/FindRequests";
import { PageHeading } from "../components/PageHeading";
import { EmptyState, ErrorPanel } from "../components/States";
import { useSession } from "../queries";
import { useServices } from "../services";
import type { BrowseBook, FollowKind } from "./contract";
import { useFollow } from "./queries";
import "./browse.css";

export const HARDCOVER = "https://hardcover.app";

export function BrowseFrame({ eyebrow, title, lede, children }: { eyebrow: string; title: string; lede: ReactNode; children: ReactNode }) {
  const { mode } = useServices();
  const session = useSession();
  const hardcover = useHardcoverBrowse();
  const headingId = useId();
  if (mode === "go") return <Navigate to="/discover" replace />;
  return (
    <section className="discover browse" aria-labelledby={headingId}>
      <header className="page-heading">
        <p className="eyebrow">{eyebrow}</p>
        <PageHeading id={headingId}>{title}</PageHeading>
        <p className="lede">{lede}</p>
      </header>
      <FindTabs />
      {session.data && !hardcover ? <HardcoverOff /> : children}
    </section>
  );
}

function HardcoverOff() {
  return (
    <EmptyState title="Hardcover is switched off on this server">
      <p>Browsing lists and authors, and following them, needs Hardcover. You can still search the catalogues from Search books.</p>
    </EmptyState>
  );
}

function waitText(seconds: number | null): string {
  if (seconds === null || seconds <= 0) return "a few minutes";
  if (seconds < 90) return `${Math.ceil(seconds)} seconds`;
  return `${Math.ceil(seconds / 60)} minutes`;
}

export function HardcoverProblem({ error, onRetry, back }: { error: unknown; onRetry: () => void; back?: ReactNode }) {
  const session = useSession();
  const code = error instanceof ApiError ? error.code : null;
  if (code === "hardcover_off") return <HardcoverOff />;
  if (code === "hardcover_needs_access") {
    return (
      <EmptyState title="Browsing needs Hardcover access">
        <p>Shelfarr reads Hardcover with a token an administrator adds for the whole server, or with your own connected Hardcover account.</p>
        <p className="state-actions">
          {session.data?.capabilities?.administrator ? (
            <Link to="/server/$category" params={{ category: "sources" }} hash="hardcover" className="button">
              Add a Hardcover token
            </Link>
          ) : null}
          <Link to="/account/$section" params={{ section: "connections" }} hash="hardcover" className="button">
            Connect your Hardcover account
          </Link>
        </p>
      </EmptyState>
    );
  }
  if (code === "hardcover_not_found") {
    return (
      <EmptyState title="Hardcover could not find that">
        <p>It may have been removed, or it is private.</p>
        {back}
      </EmptyState>
    );
  }
  if (code === "hardcover_rate_limited" || code === "hardcover_refused" || code === "hardcover_unreachable") {
    const text =
      code === "hardcover_rate_limited"
        ? `Hardcover's rate limit was reached. Try again in about ${waitText(error instanceof ApiError ? error.retryAfterSeconds : null)}.`
        : code === "hardcover_refused"
          ? "Hardcover rejected the credentials Shelfarr used. An administrator can check the Hardcover token, or you can reconnect your account in Account ▸ Connections."
          : "Hardcover could not be reached right now. Your library is not affected.";
    return (
      <div className="state state--error" role="alert">
        <h2>{code === "hardcover_rate_limited" ? "Hardcover asked Shelfarr to slow down" : "Hardcover did not answer"}</h2>
        <p>{text}</p>
        <div className="state-actions">
          <button type="button" className="button" onClick={onRetry}>
            Try again
          </button>
          {back}
        </div>
      </div>
    );
  }
  return <ErrorPanel error={error} onRetry={onRetry} />;
}

export function NameSearch({ label, hint, initial, onSearch }: { label: string; hint: string; initial: string; onSearch: (text: string) => void }) {
  const [text, setText] = useState(initial);
  const [shown, setShown] = useState(initial);
  if (shown !== initial) {
    setShown(initial);
    setText(initial);
  }
  const inputId = useId();
  const hintId = useId();
  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    onSearch(text.trim());
  };
  return (
    <search className="discover-search">
      <form className="search" onSubmit={submit} noValidate>
        <label htmlFor={inputId}>{label}</label>
        <p id={hintId} className="field-hint">
          {hint}
        </p>
        <div className="search-row">
          <input id={inputId} type="search" name="q" value={text} maxLength={100} enterKeyHint="search" autoComplete="off" spellCheck={false} aria-describedby={hintId} onChange={(event) => setText(event.target.value)} />
          <button type="submit" className="button button--primary">
            Search
          </button>
        </div>
      </form>
    </search>
  );
}

export function plural(count: number, word: string): string {
  return `${count} ${count === 1 ? word : `${word}s`}`;
}

export function Pager({ page, hasMore, pages, onPage }: { page: number; hasMore: boolean; pages?: number; onPage: (page: number) => void }) {
  if (page <= 1 && !hasMore) return null;
  return (
    <nav className="browse-pager" aria-label="Pages">
      {page > 1 ? (
        <button type="button" className="button" onClick={() => onPage(page - 1)}>
          Previous page
        </button>
      ) : (
        <span />
      )}
      <span className="muted">{pages ? `Page ${page} of ${pages}` : `Page ${page}`}</span>
      {hasMore ? (
        <button type="button" className="button" onClick={() => onPage(page + 1)}>
          Next page
        </button>
      ) : (
        <span />
      )}
    </nav>
  );
}

function releaseText(book: BrowseBook): string | null {
  if (!book.released) return book.year !== null ? `First published ${book.year}` : null;
  const date = new Date(`${book.released}T00:00:00Z`);
  const words = new Intl.DateTimeFormat(undefined, { year: "numeric", month: "long", day: "numeric", timeZone: "UTC" }).format(date);
  return date.getTime() > Date.now() ? `Releases ${words}` : `Released ${words}`;
}

export function BookResults({ items, options, current, empty }: { items: BrowseBook[]; options: RequestOptions; current: boolean; empty: string }) {
  if (items.length === 0) {
    return (
      <EmptyState title="Nothing to show">
        <p>{empty}</p>
      </EmptyState>
    );
  }
  return (
    <ol className="discover-list">
      {items.map((item) => (
        <li key={`${item.book.source}:${item.book.id}`}>
          <CatalogueResult item={item} search={item.book.metadata ? { metadata: item.book.metadata } : {}} options={options} current={current} meta={releaseText(item)} />
        </li>
      ))}
    </ol>
  );
}

export function FollowButton({ kind, targetId, following, label, subject }: { kind: FollowKind; targetId: string | null; following: { id: string; status: string } | null; label: string; subject: string }) {
  const navigate = useNavigate();
  const follow = useFollow();
  if (following) {
    return (
      <Link to="/find/following/$followId" params={{ followId: following.id }} className="button">
        {following.status === "draft" ? "Continue preview" : "Following · manage"}
        <span className="sr-only"> {subject}</span>
      </Link>
    );
  }
  const start = () => {
    if (follow.isPending) return;
    follow.mutate({ kind, targetId }, { onSuccess: (answer) => void navigate({ to: "/find/following/$followId", params: { followId: answer.subscription.id } }) });
  };
  return (
    <span className="follow-start">
      <button type="button" className="button button--primary" aria-disabled={follow.isPending ? true : undefined} aria-busy={follow.isPending} onClick={start}>
        {follow.isPending ? "Opening the preview…" : label}
        <span className="sr-only"> {subject}</span>
      </button>
      {follow.isError ? (
        <span className="field-error" role="alert">
          {followFailure(follow.error)}
        </span>
      ) : null}
    </span>
  );
}

export function followFailure(error: unknown): string {
  const code = error instanceof ApiError ? error.code : null;
  if (code === "hardcover_connection_required") return "Connect your Hardcover account in Account ▸ Connections first. Nothing was changed.";
  if (code === "hardcover_not_found") return "Hardcover could not find that, or it is private. Nothing was changed.";
  if (code === "hardcover_rate_limited") return "Hardcover's rate limit was reached. Try again in a few minutes.";
  if (error instanceof ApiError && error.message && failureKind(error) === "conflict") return `${error.message} Nothing was changed.`;
  if (unconfirmed(error)) return "Shelfarr could not confirm whether that worked. Reload to see the current state.";
  return "That did not work. Nothing was changed.";
}
