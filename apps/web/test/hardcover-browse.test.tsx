import { afterEach, describe, expect, test } from "bun:test";
import { cleanup, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { FollowDetail, FollowItem, FollowSummary, Following, Shelf } from "../src/browse/contract";
import type { RequestOptions } from "../src/contract";
import { ACCOUNT, renderApp, session, standardServer, type FakeServer } from "./helpers";

afterEach(cleanup);

const OPTIONS: RequestOptions = { formats: ["audiobook", "ebook"], default_format: "ebook", default_language: "en", languages: [{ code: "en", name: "English" }], note_limit: 1000 };
const MEMBER = { capabilities: { administrator: false, can_upload: false, single_sign_on: false, hardcover_personal_access: false, hardcover_browse: true } };
const TOKEN = "h".repeat(32);

function book(id: string, title: string, overrides: Record<string, unknown> = {}) {
  return {
    book: { source: "hardcover", id, metadata: TOKEN },
    title,
    author: "Ada Writer",
    year: 2021,
    released: null,
    cover: { url: null, style: "clay" },
    source_name: "Hardcover",
    content_kind: "book",
    series: null,
    formats: [
      { book_type: "ebook", state: "requestable" },
      { book_type: "audiobook", state: "in_library" },
    ],
    ...overrides,
  };
}

function shelf(overrides: Partial<Shelf> = {}): Shelf {
  return {
    account: ACCOUNT,
    page: 1,
    request_options: OPTIONS,
    view: "trending",
    period: "month",
    genre: null,
    has_more: true,
    items: [book("103", "Fresh") as Shelf["items"][number]],
    periods: [
      { id: "week", label: "This week" },
      { id: "month", label: "This month" },
    ],
    genres: ["Fantasy", "Horror"],
    ...overrides,
  };
}

function hardcoverServer(capabilities: Record<string, unknown> = MEMBER): FakeServer {
  return standardServer()
    .on("GET", /\/api\/v1\/session$/, () => ({ body: session(capabilities) }))
    .on("GET", /\/api\/v1\/requests/, () => ({ body: { account: ACCOUNT, scope: "mine", items: [], page: 1, pages: 1, total: 0, counts: {} } }));
}

function summary(overrides: Partial<FollowSummary> = {}): FollowSummary {
  return {
    id: "5",
    kind: "list",
    title: "Space Opera",
    owner: "curator",
    status: "active",
    pause_reason: null,
    automatic: false,
    book_types: ["ebook"],
    snapshot: "ready",
    problem: null,
    catching_up: false,
    checked_at: null,
    version: "a".repeat(24),
    ...overrides,
  };
}

function item(id: string, title: string, overrides: Partial<FollowItem> = {}): FollowItem {
  return {
    id,
    book: { source: "hardcover", id: `9${id}`, metadata: TOKEN },
    title,
    author: "Ada Writer",
    series: null,
    series_position: null,
    cover: { url: null, style: "moss" },
    state: "pending",
    wanted: false,
    released: "2021-04-06",
    unreleased: false,
    year: 2021,
    problem: null,
    retrying: false,
    resolution: null,
    selectable: true,
    actions: ["ignore"],
    formats: [{ book_type: "ebook", state: "requestable" }],
    ...overrides,
  };
}

function detail(overrides: Partial<FollowDetail["subscription"]> = {}, items: FollowItem[] = [item("1", "First"), item("2", "Second")], extra: Partial<FollowDetail> = {}): FollowDetail {
  return {
    account: ACCOUNT,
    subscription: { ...summary(), image: null, hardcover_url: "https://hardcover.app/@curator/lists/space-opera", truncated: false, entries_seen: 2, hidden: [], automatic_limit: 10, ...overrides },
    filter: "all",
    counts: { all: items.length, new: items.length, upcoming: 0, requested: 0, attention: 0, not_requested: 0 },
    page: 1,
    pages: 1,
    total: items.length,
    formats: ["ebook", "audiobook"],
    items,
    every_released: { item_ids: items.filter((entry) => entry.selectable && !entry.unreleased).map((entry) => entry.id), limit: 1000, capped: false },
    ...extra,
  };
}

describe("Find with Hardcover", () => {
  test("the Find tabs offer Lists, Authors and Following only when Hardcover is on", async () => {
    const off = hardcoverServer({ capabilities: { ...MEMBER.capabilities, hardcover_browse: false } });
    renderApp({ server: off, url: "/sub/preview/find" });
    const tabs = await screen.findByRole("navigation", { name: "Find" });
    await waitFor(() => expect(off.called("GET", /session$/).length).toBeGreaterThan(0));
    expect(within(tabs).getAllByRole("link").map((link) => link.textContent)).toEqual(["Search books", "Requests"]);
    expect(off.called("GET", /find\/shelves/)).toHaveLength(0);
    cleanup();

    const on = hardcoverServer().on("GET", /\/find\/shelves/, () => ({ body: shelf() }));
    renderApp({ server: on, url: "/sub/preview/find/lists" });
    const warm = await screen.findByRole("navigation", { name: "Find" });
    await waitFor(() => expect(within(warm).getAllByRole("link").map((link) => [link.textContent, link.getAttribute("aria-current")])).toEqual([
      ["Search books", null],
      ["Lists", "page"],
      ["Authors", null],
      ["Following", null],
      ["Requests", null],
    ]));
  });

  test("an empty Find page shows Hardcover shelves whose books request in one click and open their Book page", async () => {
    const server = hardcoverServer()
      .on("GET", /\/find\/shelves/, (request) => ({ body: shelf(request.path.includes("period=week") ? { period: "week", has_more: false } : {}) }))
      .on("POST", /\/books\/hardcover\/103\/requests/, () => ({
        status: 201,
        body: {
          account: ACCOUNT,
          outcome: "created",
          results: [{ book_type: "ebook", outcome: "created" }],
          book: { id: "hardcover:103", also: [], details: "catalogue", title: "Fresh", author: "Ada Writer", year: 2021, description: null, cover: { url: null, style: "clay" }, source: { name: "Hardcover", url: null }, formats: [{ book_type: "ebook", state: "requested", publication: null, request: null }] },
        },
      }));
    const { router } = renderApp({ server, url: "/sub/preview/find" });
    const fresh = (await screen.findByRole("link", { name: "Fresh" })).closest("article") as HTMLElement;
    expect(server.called("GET", /find\/shelves/)[0]?.path).toBe("/sub/preview/api/v1/find/shelves?view=trending");
    expect(screen.getByRole("link", { name: "Fresh" }).getAttribute("href")).toBe(`/sub/preview/books/hardcover/103?metadata=${TOKEN}`);
    expect(within(fresh).getByRole("list", { name: "On this server" }).textContent).toBe("Ebook: not in libraryAudiobook: in library");

    await userEvent.click(screen.getByRole("button", { name: "This week" }));
    await waitFor(() => expect(router.state.location.search).toEqual({ shelf: "trending", period: "week" }));
    await waitFor(() => expect(screen.getByRole("button", { name: "This week" }).getAttribute("aria-pressed")).toBe("true"));

    const result = within(screen.getByRole("link", { name: "Fresh" }).closest("article") as HTMLElement);
    await userEvent.click(result.getByRole("checkbox", { name: "Ebook" }));
    await userEvent.click(result.getByRole("button", { name: "Request ebook of Fresh" }));
    await waitFor(() => expect(server.called("POST", /requests/)).toHaveLength(1));
    expect(server.called("POST", /requests/)[0]).toMatchObject({ path: `/sub/preview/api/v1/books/hardcover/103/requests?metadata=${TOKEN}&content_kind=book`, body: { book_type: "ebook" } });
  });

  test("a book requested from a shelf shows its new state on the shelf", async () => {
    let requested = false;
    const server = hardcoverServer()
      .on("GET", /\/find\/shelves/, () => ({ body: shelf({ items: [book("103", "Fresh", { formats: [{ book_type: "ebook", state: requested ? "requested" : "requestable" }] }) as Shelf["items"][number]] }) }))
      .on("POST", /\/books\/hardcover\/103\/requests/, () => {
        requested = true;
        return {
          status: 201,
          body: { account: ACCOUNT, outcome: "created", results: [{ book_type: "ebook", outcome: "created" }], book: { id: "hardcover:103", also: [], details: "catalogue", title: "Fresh", author: null, year: null, description: null, cover: { url: null, style: "clay" }, source: { name: "Hardcover", url: null }, formats: [{ book_type: "ebook", state: "requested", publication: null, request: null }] } },
        };
      });
    renderApp({ server, url: "/sub/preview/find" });
    await userEvent.click(await screen.findByRole("checkbox", { name: "Ebook" }));
    await userEvent.click(screen.getByRole("button", { name: "Request ebook of Fresh" }));
    await waitFor(() => expect(within(screen.getByRole("link", { name: "Fresh" }).closest("article") as HTMLElement).getByRole("list", { name: "On this server" }).textContent).toBe("Ebook: requested"));
  });

  test("without Hardcover access the page says how to get it, and an administrator is pointed at Server", async () => {
    const admin = { capabilities: { ...MEMBER.capabilities, administrator: true } };
    const server = hardcoverServer(admin).on("GET", /\/find\/lists/, () => ({ status: 409, body: { error: "hardcover_needs_access", message: "Needs access" } }));
    renderApp({ server, url: "/sub/preview/find/lists" });
    expect(await screen.findByRole("heading", { name: "Browsing needs Hardcover access" })).toBeTruthy();
    expect(screen.getByRole("link", { name: "Add a Hardcover token" }).getAttribute("href")).toBe("/sub/preview/server/sources#hardcover");
    expect(screen.getByRole("link", { name: "Connect your Hardcover account" }).getAttribute("href")).toBe("/sub/preview/account/connections#hardcover");
  });

  test("Hardcover's rate limit is explained with the wait it asked for", async () => {
    const server = hardcoverServer().on("GET", /\/find\/lists/, () => ({ status: 429, headers: { "retry-after": "120" }, body: { error: "hardcover_rate_limited", message: "Slow down" } }));
    renderApp({ server, url: "/sub/preview/find/lists?q=fantasy" });
    expect((await screen.findByRole("alert")).textContent).toContain("Try again in about 2 minutes.");
    expect(server.called("GET", /find\/lists/)[0]?.path).toBe("/sub/preview/api/v1/find/lists?q=fantasy");
  });

  test("a public list starts a follow preview, and an existing follow is managed instead", async () => {
    const list = { id: "77", name: "Space Opera", owner: "curator", description: "Big ships", books: 2, likes: 3, public: true, hardcover_url: "https://hardcover.app/@curator/lists/space-opera" };
    let following: { id: string; status: "draft" } | null = null;
    const server = hardcoverServer()
      .on("GET", /\/find\/lists\?/, () => ({ body: { account: ACCOUNT, page: 1, request_options: OPTIONS, query: "space", has_more: false, lists: [list] } }))
      .on("GET", /\/find\/lists\/77/, () => ({ body: { account: ACCOUNT, page: 1, request_options: OPTIONS, list, has_more: false, items: [book("1", "Ship One")], following } }))
      .on("POST", /\/api\/v1\/following$/, () => {
        following = { id: "5", status: "draft" };
        return { status: 201, body: { account: ACCOUNT, subscription: summary({ status: "draft" }), existing: false } };
      })
      .on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail({ status: "draft" }) }));
    const { router } = renderApp({ server, url: "/sub/preview/find/lists?q=space" });
    await userEvent.click(await screen.findByRole("link", { name: "Space Opera" }));
    expect(await screen.findByRole("link", { name: "Ship One" })).toBeTruthy();
    expect(screen.getByText("by @curator · 2 books · 3 likes")).toBeTruthy();

    await userEvent.click(screen.getByRole("button", { name: "Preview and follow list Space Opera" }));
    await waitFor(() => expect(router.state.location.pathname).toBe("/find/following/5"));
    expect(server.called("POST", /following$/)[0]?.body).toEqual({ kind: "list", target_id: "77" });
    expect(await screen.findByRole("heading", { name: "Choose what to request" })).toBeTruthy();

    await router.navigate({ to: "/find/lists/$listId", params: { listId: "77" } });
    expect((await screen.findByRole("link", { name: "Continue preview Space Opera" })).getAttribute("href")).toBe("/sub/preview/find/following/5");
  });

  test("a follow that cannot start says why and changes nothing", async () => {
    const server = hardcoverServer()
      .on("GET", /\/api\/v1\/following$/, () => ({ body: { account: ACCOUNT, connection: { state: "needs_reconnecting", username: "reader" }, catalogue: true, yours: null, subscriptions: [] } }))
      .on("GET", /\/find\/authors\/501/, () => ({ body: { account: ACCOUNT, page: 1, request_options: OPTIONS, author: { id: "501", name: "Ada Writer", bio: null, books: 1, image: null, top_titles: [], hardcover_url: null }, items: [], hidden: [], truncated: false, following: null } }))
      .on("POST", /\/api\/v1\/following$/, () => ({ status: 429, body: { error: "hardcover_rate_limited", message: "Slow down" } }));
    renderApp({ server, url: "/sub/preview/find/authors/501" });
    await userEvent.click(await screen.findByRole("button", { name: "Follow author Ada Writer" }));
    expect((await screen.findByRole("alert")).textContent).toBe("Hardcover's rate limit was reached. Try again in a few minutes.");
  });

  test("a duplicate author record opens the real author", async () => {
    const server = hardcoverServer()
      .on("GET", /\/find\/authors\/900/, () => ({ body: { account: ACCOUNT, page: 1, request_options: OPTIONS, moved_to: "501" } }))
      .on("GET", /\/find\/authors\/501/, () => ({
        body: { account: ACCOUNT, page: 1, request_options: OPTIONS, author: { id: "501", name: "Ada Writer", bio: "Writes.", books: 3, image: null, top_titles: [], hardcover_url: "https://hardcover.app/authors/ada" }, items: [book("1", "Her Novel")], hidden: [{ reason: "box sets and compilations", count: 2 }], truncated: true, following: null },
      }));
    const { router } = renderApp({ server, url: "/sub/preview/find/authors/900" });
    expect(await screen.findByRole("link", { name: "Her Novel" })).toBeTruthy();
    expect(router.state.location.pathname).toBe("/find/authors/501");
    expect(screen.getByText("Hidden: 2 records")).toBeTruthy();
    expect(screen.getByText(/only the newest and upcoming ones are shown here/)).toBeTruthy();
  });
});

describe("Following in the warm interface", () => {
  const overview: Following = {
    account: ACCOUNT,
    connection: { state: "active", username: "reader" },
    catalogue: true,
    yours: { want_to_read: { following: null }, lists: [{ id: "78", name: "Private picks", owner: "reader", description: null, books: 4, likes: 0, public: false, hardcover_url: null, following: { id: "6", status: "active" } }], problem: "rate_limited" },
    subscriptions: [{ ...summary({ automatic: true, checked_at: new Date(Date.now() - 5 * 60_000).toISOString() }), counts: { pending: 2, upcoming: 0, queued: 0, requested: 1, failed: 1 } }],
  };

  test("the overview shows the member's shelves and lists, what they follow and how each follow is doing", async () => {
    const server = hardcoverServer().on("GET", /\/api\/v1\/following$/, () => ({ body: overview }));
    renderApp({ server, url: "/sub/preview/find/following" });
    const want = await screen.findByRole("article", { name: "Want to Read" });
    expect(within(want).getByText("Your Hardcover shelf (@reader)")).toBeTruthy();
    expect(within(want).getByRole("button", { name: "Preview Want to Read" })).toBeTruthy();
    const picks = screen.getByRole("article", { name: "Private picks" });
    expect(within(picks).getByText("4 books · Private")).toBeTruthy();
    expect(within(picks).getByRole("link", { name: "Following · manage Private picks" }).getAttribute("href")).toBe("/sub/preview/find/following/6");
    expect(screen.getByText("Hardcover's rate limit was reached; your lists will load again shortly.")).toBeTruthy();
    const row = screen.getByRole("link", { name: "Space Opera" }).closest("li") as HTMLElement;
    expect(row.textContent).toContain("Auto-request on");
    expect(row.textContent).toContain("Checked 5 minutes ago");
    expect(within(row).getByRole("list", { name: "Books" }).textContent).toBe("2 new1 requested1 failed");
  });

  test("without a usable connection the overview offers to reconnect and still lists follows", async () => {
    const server = hardcoverServer().on("GET", /\/api\/v1\/following$/, () => ({ body: { ...overview, connection: { state: "needs_reconnecting", username: "reader" }, yours: null } }));
    renderApp({ server, url: "/sub/preview/find/following" });
    expect((await screen.findByRole("link", { name: "Reconnect Hardcover" })).getAttribute("href")).toBe("/sub/preview/account/connections#hardcover");
    expect(screen.queryByRole("article", { name: "Want to Read" })).toBeNull();
    expect(screen.getByRole("link", { name: "Space Opera" })).toBeTruthy();
  });

  test("a preview keeps checking while Hardcover loads, then confirms the chosen books and formats", async () => {
    let snapshot: FollowSummary["snapshot"] = "loading";
    const server = hardcoverServer()
      .on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail({ status: "draft", snapshot }, snapshot === "ready" ? [item("1", "First"), item("2", "Second")] : []) }))
      .on("POST", /\/following\/5\/confirm/, () => ({ body: { account: ACCOUNT, subscription: summary(), notice: "Following Space Opera. Queued 1 book for request. New additions will be listed here for you to review." } }));
    renderApp({ server, url: "/sub/preview/find/following/5" });
    expect(await screen.findByText(/Loading entries from Hardcover/)).toBeTruthy();
    expect((screen.getByRole("button", { name: "Follow and request selected" }) as HTMLButtonElement).disabled).toBe(true);
    snapshot = "ready";
    await waitFor(() => expect(screen.getByRole("checkbox", { name: "Select First" })).toBeTruthy(), { timeout: 5000 });

    await userEvent.click(screen.getByRole("checkbox", { name: "Select First" }));
    await userEvent.click(within(screen.getByRole("group", { name: "Formats" })).getByRole("checkbox", { name: "Audiobook" }));
    expect(screen.getByText("1 book selected on this page")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Follow and request selected" }));
    await waitFor(() => expect(server.called("POST", /confirm/)).toHaveLength(1));
    expect(server.called("POST", /confirm/)[0]?.body).toEqual({ book_types: ["ebook", "audiobook"], automatic: false, item_ids: ["1"], released_only: false, version: "a".repeat(24) });
    expect(await screen.findByText("Following Space Opera. Queued 1 book for request. New additions will be listed here for you to review.")).toBeTruthy();
  });

  test("choices made on a preview are dropped when the preview is read again from Hardcover or rebuilt for another account", async () => {
    let version = "a".repeat(24);
    const server = hardcoverServer()
      .on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail({ status: "draft", version }) }))
      .on("POST", /\/following\/5\/confirm/, () => ({ body: { account: ACCOUNT, subscription: summary(), notice: "Following Space Opera." } }));
    const { services } = renderApp({ server, url: "/sub/preview/find/following/5" });
    await userEvent.click(await screen.findByRole("checkbox", { name: "Select First" }));
    await userEvent.click(screen.getByRole("checkbox", { name: "Request books added to this list later automatically" }));
    await userEvent.click(screen.getByRole("checkbox", { name: "Request every released book in this preview that is not already in Shelfarr" }));
    version = "b".repeat(24);
    await services.queryClient.invalidateQueries();
    await waitFor(() => expect((screen.getByRole("checkbox", { name: "Select First" }) as HTMLInputElement).checked).toBe(false));
    await userEvent.click(screen.getByRole("button", { name: "Follow and request selected" }));
    await waitFor(() => expect(server.called("POST", /confirm/)).toHaveLength(1));
    expect(server.called("POST", /confirm/)[0]?.body).toEqual({ book_types: ["ebook"], automatic: false, item_ids: [], released_only: false, version: "b".repeat(24) });
  });

  test("a followed list requests selected books, dismisses one and pauses", async () => {
    const server = hardcoverServer()
      .on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail() }))
      .on("POST", /\/following\/5\/request/, () => ({ body: { account: ACCOUNT, subscription: summary(), notice: "Queued 2 books for request." } }))
      .on("POST", /\/following\/5\/items\/2/, () => ({ body: { account: ACCOUNT, subscription: summary() } }))
      .on("POST", /\/following\/5\/pause/, () => ({ body: { account: ACCOUNT, subscription: summary({ status: "paused" }), notice: "Paused. Nothing new will be requested until you resume." } }));
    renderApp({ server, url: "/sub/preview/find/following/5" });
    await userEvent.click(await screen.findByRole("checkbox", { name: "Select all on this page" }));
    await userEvent.click(screen.getByRole("button", { name: "Request selected" }));
    await waitFor(() => expect(server.called("POST", /request$/)).toHaveLength(1));
    expect(server.called("POST", /request$/)[0]?.body).toEqual({ book_types: ["ebook"], item_ids: ["1", "2"], released_only: false });
    expect(await screen.findByText("Queued 2 books for request.")).toBeTruthy();

    await userEvent.click(screen.getByRole("button", { name: "Dismiss Second" }));
    await waitFor(() => expect(server.called("POST", /items\/2/)[0]?.body).toEqual({ change: "ignore" }));
    await userEvent.click(screen.getByRole("button", { name: "Pause" }));
    expect(await screen.findByText("Paused. Nothing new will be requested until you resume.")).toBeTruthy();
  });

  test("a preview confirmed in another tab is refused with the server's reason, and an outage is not retried", async () => {
    const server = hardcoverServer()
      .on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail({ status: "draft" }) }))
      .on("POST", /\/following\/5\/confirm/, () => ({ status: 409, body: { error: "following_changed", message: "This follow changed after the page was shown. Review it and try again." } }));
    renderApp({ server, url: "/sub/preview/find/following/5" });
    await userEvent.click(await screen.findByRole("checkbox", { name: "Select First" }));
    await userEvent.click(screen.getByRole("button", { name: "Follow and request selected" }));
    expect(await screen.findByText("This follow changed after the page was shown. Review it and try again. Nothing was changed.")).toBeTruthy();
    cleanup();

    const down = hardcoverServer().on("GET", /\/find\/lists/, () => ({ status: 503, body: { error: "hardcover_unreachable", message: "Down" } }));
    renderApp({ server: down, url: "/sub/preview/find/lists" });
    expect(await screen.findByRole("heading", { name: "Hardcover did not answer" })).toBeTruthy();
    expect(down.called("GET", /find\/lists/)).toHaveLength(1);
  });

  test("exactly one book filter is current, whether the server or the address chose it", async () => {
    const server = hardcoverServer().on("GET", /\/api\/v1\/following\/5/, (request) => ({
      body: detail({}, undefined, { filter: request.path.includes("filter=new") ? "new" : "all", counts: { all: 2, new: 2, upcoming: 0, requested: 0, attention: 0, not_requested: 1 } }),
    }));
    const { router } = renderApp({ server, url: "/sub/preview/find/following/5" });
    await screen.findByRole("navigation", { name: "Filter books" });
    const current = () => within(screen.getByRole("navigation", { name: "Filter books" })).getAllByRole("link").filter((link) => link.getAttribute("aria-current") === "page").map((link) => link.textContent);
    await waitFor(() => expect(current()).toEqual(["All 2"]));
    await userEvent.click(within(screen.getByRole("navigation", { name: "Filter books" })).getByRole("link", { name: "New 2" }));
    await waitFor(() => expect(router.state.location.search).toEqual({ filter: "new" }));
    await waitFor(() => expect(current()).toEqual(["New 2"]));
  });

  test("every released book sends the ids the server listed when it was ticked, never ones a later refresh added", async () => {
    let listed = ["1", "2"];
    const server = hardcoverServer()
      .on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail({}, [item("1", "First"), item("2", "Second")], { every_released: { item_ids: listed, limit: 1000, capped: listed.length >= 1000 } }) }))
      .on("POST", /\/following\/5\/request/, () => ({ body: { account: ACCOUNT, subscription: summary(), notice: "Queued 2 books for request." } }));
    const { services } = renderApp({ server, url: "/sub/preview/find/following/5" });
    await userEvent.click(await screen.findByRole("checkbox", { name: "Select First" }));
    await userEvent.click(screen.getByRole("checkbox", { name: "Every released book not yet requested" }));
    const label = "2 books, across all pages of this follow. Books found after you tick this, or dismissed or postponed since, are not included.";
    expect(screen.getByText(label)).toBeTruthy();
    listed = Array.from({ length: 1000 }, (_, index) => String(index + 1));
    await services.queryClient.invalidateQueries();
    await waitFor(() => expect(server.called("GET", /following\/5/).length).toBeGreaterThan(1));
    expect(screen.getByText(label)).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Request selected" }));
    await waitFor(() => expect(server.called("POST", /request$/)).toHaveLength(1));
    expect(server.called("POST", /request$/)[0]?.body).toEqual({ book_types: ["ebook"], item_ids: ["1", "2"], released_only: true });
  });

  test("a preview's every-released choice explains a capped set and sends exactly that set", async () => {
    const ids = Array.from({ length: 1000 }, (_, index) => String(index + 1));
    const server = hardcoverServer()
      .on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail({ status: "draft" }, undefined, { pages: 30, total: 1400, every_released: { item_ids: ids, limit: 1000, capped: true } }) }))
      .on("POST", /\/following\/5\/confirm/, () => ({ body: { account: ACCOUNT, subscription: summary(), notice: "Following Space Opera." } }));
    renderApp({ server, url: "/sub/preview/find/following/5" });
    await userEvent.click(await screen.findByRole("checkbox", { name: "Request every released book in this preview that is not already in Shelfarr" }));
    expect(screen.getByText("1000 books, the first 1000 by when Shelfarr found them. Books found after you tick this, or dismissed or postponed since, are not included.")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Follow and request selected" }));
    await waitFor(() => expect(server.called("POST", /confirm/)).toHaveLength(1));
    expect(server.called("POST", /confirm/)[0]?.body).toEqual({ book_types: ["ebook"], automatic: false, item_ids: ids, released_only: true, version: "a".repeat(24) });
  });

  test("settings refuse an empty format choice before asking the server", async () => {
    const server = hardcoverServer().on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail() }));
    renderApp({ server, url: "/sub/preview/find/following/5" });
    await userEvent.click(await screen.findByText("Settings"));
    const form = screen.getByRole("form", { name: "Follow settings" });
    await userEvent.click(within(form).getByRole("checkbox", { name: "Ebook" }));
    await userEvent.click(within(form).getByRole("button", { name: "Save settings" }));
    expect(within(form).getByText("Choose at least one format to request.")).toBeTruthy();
    expect(server.called("PUT", /settings/)).toHaveLength(0);
  });

  test("a refused resume explains why, and stopping returns to the overview", async () => {
    const server = hardcoverServer()
      .on("GET", /\/api\/v1\/following$/, () => ({ body: { ...overview, subscriptions: [] } }))
      .on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail({ status: "paused", pause_reason: "Reconnect your Hardcover account to resume." }) }))
      .on("POST", /\/following\/5\/resume/, () => ({ status: 409, body: { error: "hardcover_connection_required", message: "Connect your Hardcover account in Account first." } }))
      .on("POST", /\/following\/5\/stop/, () => ({ body: { account: ACCOUNT, notice: "Stopped following Space Opera. Existing requests were kept." } }));
    const { router } = renderApp({ server, url: "/sub/preview/find/following/5" });
    expect(await screen.findByText("Paused: Reconnect your Hardcover account to resume.")).toBeTruthy();
    await userEvent.click(screen.getByRole("button", { name: "Resume" }));
    expect(await screen.findByText("Connect your Hardcover account in Account ▸ Connections first. Nothing was changed.")).toBeTruthy();

    await userEvent.click(screen.getByRole("button", { name: "Stop following" }));
    await userEvent.click(within(screen.getByRole("group", { name: "Stop following Space Opera? Requests already created are kept." })).getByRole("button", { name: "Stop following" }));
    await waitFor(() => expect(router.state.location.pathname).toBe("/find/following"));
  });

  test("a follow stopped in another tab drops its books and controls when the page reads it again", async () => {
    let gone = false;
    const server = hardcoverServer().on("GET", /\/api\/v1\/following\/5/, () => (gone ? { status: 404, body: { error: "not_found" } } : { body: detail() }));
    const { services } = renderApp({ server, url: "/sub/preview/find/following/5" });
    expect(await screen.findByRole("checkbox", { name: "Select First" })).toBeTruthy();
    gone = true;
    await services.queryClient.invalidateQueries();
    expect(await screen.findByRole("heading", { name: "This follow is not here any more" })).toBeTruthy();
    expect(screen.queryByRole("checkbox", { name: "Select First" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Pause" })).toBeNull();
    expect(screen.queryByRole("heading", { name: "Space Opera" })).toBeNull();
  });

  test("Check now keeps reading the follow until the queued check has had time to finish", async () => {
    let checked: string | null = null;
    const server = hardcoverServer()
      .on("GET", /\/api\/v1\/following\/5/, () => ({ body: detail({ checked_at: checked }) }))
      .on("POST", /\/following\/5\/check/, () => ({ body: { account: ACCOUNT, subscription: summary(), notice: "Checking Hardcover for changes.", outcome: "checking" } }));
    renderApp({ server, url: "/sub/preview/find/following/5" });
    await userEvent.click(await screen.findByRole("button", { name: "Check now" }));
    expect(await screen.findByText("Checking Hardcover for changes.")).toBeTruthy();
    const reads = server.called("GET", /following\/5/).length;
    checked = new Date().toISOString();
    await waitFor(() => expect(server.called("GET", /following\/5/).length).toBeGreaterThan(reads + 1), { timeout: 8000 });
    expect(await screen.findByText(/^Checked/)).toBeTruthy();
  }, 15000);

  test("a follow that was stopped elsewhere, or belongs to someone else, says so", async () => {
    const server = hardcoverServer().on("GET", /\/api\/v1\/following\/9/, () => ({ status: 404, body: { error: "not_found" } }));
    renderApp({ server, url: "/sub/preview/find/following/9" });
    expect(await screen.findByRole("heading", { name: "This follow is not here any more" })).toBeTruthy();
    expect(screen.getByRole("link", { name: "Back to Following" }).getAttribute("href")).toBe("/sub/preview/find/following");
  });
});
