import { getRouteApi, useNavigate } from "@tanstack/react-router";
import { useId, useState, type FormEvent } from "react";
import { useHardcoverBrowse } from "../components/FindRequests";
import { Loading } from "../components/States";
import { BookResults, HARDCOVER, HardcoverProblem, Pager } from "./BrowseParts";
import type { ShelfView } from "./contract";
import { useShelf } from "./queries";

const routeApi = getRouteApi("/find");

const VIEWS: readonly { view: ShelfView; label: string; note: string }[] = [
  { view: "trending", label: "Trending", note: "Most read on Hardcover." },
  { view: "new", label: "New releases", note: "Released in the last 90 days, most-saved on Hardcover first." },
  { view: "upcoming", label: "Coming soon", note: "Releasing in the next six months, most-anticipated first. Follow an author to have their new books requested when they come out." },
  { view: "genre", label: "By genre", note: "Popular books in a genre on Hardcover." },
];

export function Shelves() {
  const hardcover = useHardcoverBrowse();
  return hardcover ? <ShelfBrowser /> : null;
}

function ShelfBrowser() {
  const search = routeApi.useSearch();
  const navigate = useNavigate();
  const headingId = useId();
  const view = search.shelf ?? "trending";
  const choice = { view, period: search.period, genre: search.genre, page: search.page };
  const waitingForGenre = view === "genre" && !search.genre;
  const shelf = useShelf(choice);
  const go = (next: { shelf?: ShelfView; period?: string | undefined; genre?: string | undefined; page?: string | undefined }) =>
    void navigate({ to: "/find", search: { ...next }, resetScroll: false });
  const note = VIEWS.find((entry) => entry.view === view)?.note ?? "";
  return (
    <section className="browse-shelves" aria-labelledby={headingId}>
      <div className="section-heading">
        <h2 id={headingId}>Browse Hardcover</h2>
        <a href={HARDCOVER} target="_blank" rel="noopener noreferrer" className="muted">
          Book data from Hardcover<span className="sr-only"> (opens in a new tab)</span>
        </a>
      </div>
      <ul className="browse-choices" aria-label="Shelves">
        {VIEWS.map((entry) => (
          <li key={entry.view}>
            <button type="button" className="filter-link" aria-pressed={view === entry.view} onClick={() => go({ shelf: entry.view })}>
              {entry.label}
            </button>
          </li>
        ))}
      </ul>
      <p className="muted">{note}</p>
      {view === "trending" && shelf.data ? (
        <ul className="browse-choices" aria-label="Trending period">
          {shelf.data.periods.map((period) => (
            <li key={period.id}>
              <button type="button" className="filter-link" aria-pressed={shelf.data.period === period.id} onClick={() => go({ shelf: "trending", period: period.id })}>
                {period.label}
              </button>
            </li>
          ))}
        </ul>
      ) : null}
      {view === "genre" ? <GenrePicker genres={shelf.data?.genres ?? []} current={search.genre ?? ""} onPick={(genre) => go({ shelf: "genre", genre })} /> : null}
      {waitingForGenre ? <p>Pick a genre to see popular books in it.</p> : null}
      {shelf.isPending ? <Loading label="Loading books from Hardcover…" /> : null}
      {shelf.isError ? <HardcoverProblem error={shelf.error} onRetry={() => void shelf.refetch()} /> : null}
      {shelf.data && !shelf.isError && !waitingForGenre ? (
        <>
          <BookResults items={shelf.data.items} options={shelf.data.request_options} current={!shelf.isFetching} empty="Hardcover returned no books for this shelf." />
          <Pager page={shelf.data.page} hasMore={shelf.data.has_more} onPage={(page) => go({ shelf: view, period: search.period, genre: search.genre, page: String(page) })} />
        </>
      ) : null}
    </section>
  );
}

function GenrePicker({ genres, current, onPick }: { genres: string[]; current: string; onPick: (genre: string) => void }) {
  const [text, setText] = useState(current);
  const inputId = useId();
  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (text.trim() !== "") onPick(text.trim());
  };
  return (
    <div className="browse-genres">
      <ul className="browse-choices" aria-label="Genres">
        {genres.map((genre) => (
          <li key={genre}>
            <button type="button" className="filter-link" aria-pressed={current.toLowerCase() === genre.toLowerCase()} onClick={() => onPick(genre)}>
              {genre}
            </button>
          </li>
        ))}
      </ul>
      <search>
        <form className="search" onSubmit={submit} noValidate>
          <label htmlFor={inputId}>Another genre</label>
          <div className="search-row">
            <input id={inputId} type="search" name="genre" value={text} maxLength={60} placeholder="For example Cozy Mystery" autoComplete="off" onChange={(event) => setText(event.target.value)} />
            <button type="submit" className="button">
              Browse
            </button>
          </div>
        </form>
      </search>
    </div>
  );
}
