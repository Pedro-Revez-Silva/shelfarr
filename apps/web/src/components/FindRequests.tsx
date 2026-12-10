import { Link, useLocation } from "@tanstack/react-router";
import { useId } from "react";
import type { RequestSummary } from "../contract";
import { useRequests, useSession } from "../queries";
import { useServices } from "../services";
import { StatusBadges } from "./requestText";

const OPEN_STATUSES = new Set<RequestSummary["status"]>(["pending", "searching", "not_found", "downloading", "processing", "awaiting_purchase"]);
const SHOWN = 5;

type FindTab = "search" | "lists" | "authors" | "following" | "requests";

const HARDCOVER_TABS = [
  { tab: "lists", to: "/find/lists", label: "Lists" },
  { tab: "authors", to: "/find/authors", label: "Authors" },
  { tab: "following", to: "/find/following", label: "Following" },
] as const;

function findTab(pathname: string): FindTab {
  const match = /(?:^|\/)(?:find\/(lists|authors|following)|(requests))(?:\/|$)/.exec(pathname);
  if (match?.[2]) return "requests";
  return (match?.[1] as FindTab | undefined) ?? "search";
}

export function useHardcoverBrowse(): boolean {
  const { mode } = useServices();
  return useSession().data?.capabilities?.hardcover_browse === true && mode === "rails";
}

export function FindTabs() {
  const { mode } = useServices();
  const current = findTab(useLocation({ select: (location) => location.pathname }));
  const hardcover = useHardcoverBrowse();
  const page = (tab: FindTab) => (current === tab ? "page" : undefined);
  return (
    <nav className="find-tabs" aria-label="Find">
      <ul>
        <li>
          <Link to={mode === "go" ? "/discover" : "/find"} className="filter-link" aria-current={page("search")} activeProps={{}} activeOptions={{ exact: true, includeSearch: false }}>
            Search books
          </Link>
        </li>
        {hardcover
          ? HARDCOVER_TABS.map((entry) => (
              <li key={entry.tab}>
                <Link to={entry.to} className="filter-link" aria-current={page(entry.tab)} activeProps={{}}>
                  {entry.label}
                </Link>
              </li>
            ))
          : null}
        <li>
          <Link to="/requests" className="filter-link" aria-current={page("requests")} activeProps={{}}>
            Requests
          </Link>
        </li>
      </ul>
    </nav>
  );
}

export function YourRequests() {
  const list = useRequests({});
  const headingId = useId();
  const open = (list.data?.items ?? []).filter((request) => OPEN_STATUSES.has(request.status) && (list.data?.scope !== "all" || request.requested_by?.self !== false)).slice(0, SHOWN);
  if (!list.data || open.length === 0) {
    return list.data ? (
      <p className="find-requests-link">
        <Link to="/requests">All requests</Link>
      </p>
    ) : null;
  }
  return (
    <section className="your-requests" aria-labelledby={headingId}>
      <div className="section-heading">
        <h2 id={headingId}>Your requests</h2>
        <Link to="/requests">All requests</Link>
      </div>
      <ul className="your-requests-list">
        {open.map((request) => (
          <li key={request.id}>
            <p className="your-request-title">
              <Link to="/requests/$requestId" params={{ requestId: request.id }} className="request-link">
                {request.title}
              </Link>
              {request.author ? <span className="request-meta">{request.author}</span> : null}
            </p>
            <StatusBadges request={request} />
          </li>
        ))}
      </ul>
    </section>
  );
}
