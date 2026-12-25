import { afterEach, describe, expect, test } from "bun:test";
import { cleanup, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { Book, BookCollection, BookCollectionItem, CatalogueAnswer, RequestOptions } from "../src/contract";
import { ACCOUNT, deferred, page, renderApp, session, standardServer, summary, type FakeServer } from "./helpers";

afterEach(cleanup);

const COMIC_OPTIONS: RequestOptions = { formats: ["comicbook"], default_format: "ask", default_language: "en", languages: [{ code: "en", name: "English" }], note_limit: 1000 };
const BOOK_OPTIONS: RequestOptions = { ...COMIC_OPTIONS, formats: ["audiobook", "ebook"], default_format: "ebook" };

function comicBook(overrides: Partial<Book> = {}): Book {
  return {
    id: "comic_vine:4000-77",
    also: [],
    details: "catalogue",
    title: "Saga - #1",
    author: "Brian K. Vaughan",
    year: 2012,
    description: null,
    cover: { url: null, style: "plum" },
    source: { name: "Comic Vine", url: null },
    formats: [{ book_type: "comicbook", state: "requestable", publication: null, request: null }],
    request_options: COMIC_OPTIONS,
    ...overrides,
  };
}

function issue(number: number, state: BookCollectionItem["formats"][number]["state"] = "requestable"): BookCollectionItem {
  return {
    book: { source: "comic_vine", id: `4000-${number}` },
    title: `Saga - #${number}`,
    cover: { url: null, style: "clay" },
    position: String(number),
    released: `2012-0${number}-01`,
    formats: [{ book_type: "comicbook", state }],
  };
}

function saga(items: BookCollectionItem[], overrides: Partial<BookCollection> = {}): BookCollection {
  return { source: "comic_vine", id: "4050-9", title: "Saga", content_kind: "graphic", formats: ["comicbook"], truncated: false, items, request_options: COMIC_OPTIONS, ...overrides };
}

type Answer = { status?: number; body: unknown };

function seriesServer(book: Book, collection: () => Answer | Promise<Answer>): FakeServer {
  const path = book.id.replace(":", "\\/");
  return standardServer()
    .on("GET", /\/api\/v1\/session$/, () => ({ body: session() }))
    .on("GET", new RegExp(`/api/v1/books/${path}(\\?|$)`), () => ({ body: { account: ACCOUNT, book } }))
    .on("GET", new RegExp(`/api/v1/books/${path}/collection`), collection);
}

describe("Find with comics", () => {
  const answer: CatalogueAnswer = {
    account: ACCOUNT,
    query: "saga",
    providers: ["Open Library", "Comic Vine"],
    unavailable: [],
    items: [
      {
        book: { source: "comic_vine", id: "4000-77", metadata: "c".repeat(32) },
        title: "Saga - #1",
        author: "Brian K. Vaughan",
        year: 2012,
        cover: { url: null, style: "plum" },
        source_name: "Comic Vine",
        content_kind: "graphic",
        series: "Saga",
        formats: [{ book_type: "comicbook", state: "requestable" }],
      },
      {
        book: { source: "openlibrary", id: "OL900W", metadata: null },
        title: "Middlemarch",
        author: "George Eliot",
        year: 1871,
        cover: { url: null, style: "moss" },
        source_name: "Open Library",
        formats: [
          { book_type: "ebook", state: "requestable" },
          { book_type: "audiobook", state: "requestable" },
        ],
      },
    ],
    request_options: BOOK_OPTIONS,
    graphic_request_options: COMIC_OPTIONS,
  };

  test("opens a matching library copy while the catalogue is still loading", async () => {
    const catalogues = deferred<{ body: CatalogueAnswer }>();
    const server = standardServer()
      .on("GET", /\/api\/v1\/library\?/, () => ({ body: page([summary({ title: "Saga from my shelf" })]) }))
      .on("GET", /\/api\/v1\/discover\?/, () => catalogues.promise);
    renderApp({ server, url: "/sub/preview/find?q=saga" });

    const shelf = await screen.findByRole("region", { name: "On your shelf" });
    expect(within(shelf).getByRole("link", { name: "Saga from my shelf" }).getAttribute("href")).toBe("/sub/preview/library/7");
    expect(server.called("GET", /\/api\/v1\/library\?q=saga/)).toHaveLength(1);
    expect(screen.queryByRole("heading", { name: "From the catalogue" })).toBeNull();
    catalogues.resolve({ body: answer });
  });

  test("searches everything by default, shows a comic with its series and single format, and requests the comic in one click", async () => {
    const server = standardServer()
      .on("GET", /\/api\/v1\/discover\?/, () => ({ body: answer }))
      .on("POST", /\/books\/comic_vine\/4000-77\/requests/, () => ({
        status: 201,
        body: { account: ACCOUNT, outcome: "created", results: [{ book_type: "comicbook", outcome: "created" }], book: comicBook({ formats: [{ book_type: "comicbook", state: "requested", publication: null, request: null }] }) },
      }));
    renderApp({ server, url: "/sub/preview/find?q=saga" });
    const comic = (await screen.findByRole("link", { name: "Saga - #1" })).closest("article") as HTMLElement;
    expect(server.called("GET", /discover\?/)[0]?.path).toBe("/sub/preview/api/v1/discover?q=saga&kind=all");
    expect(within(comic).getByText("Comic · Part of Saga · First published 2012 · From Comic Vine")).toBeTruthy();
    expect(within(comic).getByRole("list", { name: "On this server" }).textContent).toBe("Comic: not in library");
    const book = screen.getByRole("link", { name: "Middlemarch" }).closest("article") as HTMLElement;
    expect(within(book).getAllByRole("button").map((button) => button.textContent)).toEqual(["Request of Middlemarch"]);

    await userEvent.click(within(comic).getByRole("button", { name: "Request comic of Saga - #1" }));
    await waitFor(() => expect(server.called("POST", /requests/)).toHaveLength(1));
    expect(server.called("POST", /requests/)[0]).toMatchObject({ path: `/sub/preview/api/v1/books/comic_vine/4000-77/requests?metadata=${"c".repeat(32)}&content_kind=graphic`, body: { book_type: "comicbook" } });
    expect((await within(comic).findByText(/^Comic requested\./)).textContent).toContain("Follow it on its page");
  });

  test("searching for comics only is a choice made with the search, carried to the Book page and back", async () => {
    const server = standardServer().on("GET", /\/api\/v1\/discover\?/, () => ({ body: answer }));
    const { router } = renderApp({ server, url: "/sub/preview/find?q=saga" });
    await screen.findByRole("link", { name: "Saga - #1" });
    const filter = screen.getByRole("group", { name: "Search for" });
    expect(within(filter).getAllByRole("radio").map((radio) => [radio.parentElement?.textContent, (radio as HTMLInputElement).checked])).toEqual([
      ["Everything", true],
      ["Books", false],
      ["Comics and manga", false],
    ]);
    await userEvent.click(within(filter).getByRole("radio", { name: "Comics and manga" }));
    expect(server.called("GET", /discover\?/)).toHaveLength(1);
    await userEvent.click(screen.getByRole("button", { name: "Search" }));
    await waitFor(() => expect(router.state.location.search).toEqual({ q: "saga", kind: "graphic" }));
    await waitFor(() => expect(server.called("GET", /discover\?/).at(-1)?.path).toBe("/sub/preview/api/v1/discover?q=saga&kind=graphic"));
    expect((await screen.findByRole("link", { name: "Saga - #1" })).getAttribute("href")).toBe(`/sub/preview/books/comic_vine/4000-77?q=saga&kind=graphic&metadata=${"c".repeat(32)}&content_kind=graphic`);
  });
  test("an address with an unknown search kind searches everything", async () => {
    const server = standardServer().on("GET", /\/api\/v1\/discover\?/, () => ({ body: answer }));
    renderApp({ server, url: "/sub/preview/find?q=saga&kind=comics" });
    await screen.findByRole("link", { name: "Saga - #1" });
    expect(server.called("GET", /discover\?/).map((request) => request.path)).toEqual(["/sub/preview/api/v1/discover?q=saga&kind=all"]);
    expect(within(screen.getByRole("group", { name: "Search for" })).getByRole("radio", { name: "Everything" })).toHaveProperty("checked", true);
  });
});

describe("a Book page opened from a classified link", () => {
  test("sends the link's classification with every read and request, so a catalogue graphic novel stays a comic", async () => {
    const novel = comicBook({ id: "google_books:gN0vel1", title: "Night Harbour", source: { name: "Google Books", url: null } });
    const server = standardServer()
      .on("GET", /\/api\/v1\/session$/, () => ({ body: session() }))
      .on("GET", /\/api\/v1\/books\/google_books\/gN0vel1(\?|$)/, () => ({ body: { account: ACCOUNT, book: novel } }))
      .on("POST", /\/books\/google_books\/gN0vel1\/requests/, () => ({ status: 201, body: { account: ACCOUNT, outcome: "created", results: [{ book_type: "comicbook", outcome: "created" }], book: novel } }));
    renderApp({ server, url: "/sub/preview/books/google_books/gN0vel1?content_kind=graphic&q=night" });
    await userEvent.click(await screen.findByRole("button", { name: "Request comic of Night Harbour" }));
    await waitFor(() => expect(server.called("POST", /requests/)).toHaveLength(1));
    expect(server.called("GET", /books\/google_books/)[0]?.path).toBe("/sub/preview/api/v1/books/google_books/gN0vel1?content_kind=graphic");
    expect(server.called("POST", /requests/)[0]).toMatchObject({ path: "/sub/preview/api/v1/books/google_books/gN0vel1/requests?content_kind=graphic", body: { book_type: "comicbook" } });
    expect(server.called("GET", /collection/)).toHaveLength(0);
  });
});

describe("a series on the Book page", () => {
  test("lists every issue with its state, selects the requestable ones, asks before requesting several, and says they were queued", async () => {
    let items = [issue(1), issue(2, "in_library"), issue(3), issue(4, "requested_by_someone"), issue(5)];
    const server = seriesServer(comicBook(), () => ({ body: { account: ACCOUNT, collection: saga(items) } })).on("POST", /\/collection\/requests/, () => {
      items = items.map((item) => (item.formats[0]?.state === "requestable" && item.book.id !== "4000-5" ? { ...item, formats: [{ book_type: "comicbook", state: "requested" }] } : item));
      return { status: 202, body: { account: ACCOUNT, outcome: "queued", book_types: ["comicbook"], count: 2 } };
    });
    renderApp({ server, url: `/sub/preview/books/comic_vine/4000-77?metadata=${"c".repeat(32)}&q=saga` });
    const series = await screen.findByRole("region", { name: "Issues in Saga" });
    expect(within(screen.getByRole("region", { name: "On this server" })).getByRole("button", { name: "Request comic of Saga - #1" })).toBeTruthy();
    expect(server.called("GET", /collection/)[0]?.path).toBe(`/sub/preview/api/v1/books/comic_vine/4000-77/collection?metadata=${"c".repeat(32)}`);
    const rows = within(series).getAllByRole("listitem").filter((row) => row.classList.contains("series-item"));
    expect(rows.map((row) => [within(row).queryByRole("checkbox") !== null, within(row).getByRole("list", { name: "On this server" }).textContent])).toEqual([
      [true, "Comic: not in library"],
      [false, "Comic: in library"],
      [true, "Comic: not in library"],
      [false, "Comic: requested by someone here"],
      [true, "Comic: not in library"],
    ]);
    expect(within(rows[0]!).getByRole("link", { name: "Saga - #1" }).getAttribute("href")).toBe("/sub/preview/books/comic_vine/4000-1?q=saga&content_kind=graphic");
    expect(within(series).getByRole("checkbox", { name: "Saga - #3" })).toHaveProperty("checked", true);
    const all = within(series).getByRole("checkbox", { name: "Select every issue that can be requested" }) as HTMLInputElement;
    expect([all.checked, all.indeterminate, within(series).getByText(/issues? selected$/).textContent]).toEqual([true, false, "3 issues selected"]);

    await userEvent.click(within(series).getByRole("checkbox", { name: "Saga - #5" }));
    expect([all.checked, all.indeterminate]).toEqual([false, true]);
    await userEvent.click(within(series).getByRole("button", { name: "Request 2 issues" }));
    expect(server.called("POST", /collection/)).toHaveLength(0);
    const confirm = within(series).getByRole("group", { name: "Request 2 issues?" });
    expect(confirm.textContent).toContain("Request 2 issues? Each one becomes its own request.");
    expect(document.activeElement).toBe(within(confirm).getByRole("button", { name: "Yes, request 2" }));
    await userEvent.click(within(confirm).getByRole("button", { name: "Keep choosing" }));
    expect(server.called("POST", /collection/)).toHaveLength(0);
    await waitFor(() => expect(document.activeElement).toBe(within(series).getByRole("button", { name: "Request 2 issues" })));

    await userEvent.click(within(series).getByRole("button", { name: "Request 2 issues" }));
    await userEvent.click(within(series).getByRole("button", { name: "Yes, request 2" }));
    await waitFor(() => expect(server.called("POST", /collection/)).toHaveLength(1));
    expect(server.called("POST", /collection/)[0]).toMatchObject({
      path: `/sub/preview/api/v1/books/comic_vine/4000-77/collection/requests?metadata=${"c".repeat(32)}`,
      body: { book_type: "comicbook", items: ["comic_vine:4000-1", "comic_vine:4000-3"] },
    });
    const queued = await within(series).findByRole("status");
    expect(queued.textContent).toBe("2 issues queued. Shelfarr adds each one as its own request in the background; any already requested or in the library by then is skipped.");
    expect(document.activeElement).toBe(queued);
    expect(within(series).getByRole("link", { name: "See your requests" }).getAttribute("href")).toBe("/sub/preview/requests");

    const bookLoads = server.called("GET", /books\/comic_vine\/4000-77\?/).length;
    await userEvent.click(within(series).getByRole("button", { name: "Check this series again" }));
    await waitFor(() => expect(server.called("GET", /books\/comic_vine\/4000-77\?/).length).toBe(bookLoads + 1));
    await waitFor(() => expect(within(series).getByRole("checkbox", { name: "Saga - #5" })).toBeTruthy());
    await waitFor(() => expect(within(series).queryByRole("checkbox", { name: "Saga - #1" }) === null).toBe(true));
    expect(within(series).getByRole("checkbox", { name: "Saga - #5" })).toHaveProperty("checked", false);
  });

  test("a single chosen title is requested without asking, a book series offers a button per format, and a refusal is said", async () => {
    const hardcover: Book = {
      ...comicBook({ id: "hardcover:12", title: "Leviathan Wakes", source: { name: "Hardcover", url: null }, request_options: BOOK_OPTIONS }),
      formats: [
        { book_type: "ebook", state: "requestable", publication: null, request: null },
        { book_type: "audiobook", state: "requestable", publication: null, request: null },
      ],
    };
    const books: BookCollectionItem[] = [
      { book: { source: "hardcover", id: "12" }, title: "Leviathan Wakes", cover: { url: null, style: "moss" }, position: "1", released: null, formats: [{ book_type: "ebook", state: "in_library" }, { book_type: "audiobook", state: "requestable" }] },
      { book: { source: "hardcover", id: "13" }, title: "Caliban's War", cover: { url: null, style: "oat" }, position: "2", released: null, formats: [{ book_type: "ebook", state: "requestable" }, { book_type: "audiobook", state: "requestable" }] },
    ];
    let refuse = false;
    const server = seriesServer(hardcover, () => ({ body: { account: ACCOUNT, collection: saga(books, { source: "hardcover", id: "33", title: "The Expanse", content_kind: "book", formats: ["ebook", "audiobook"], request_options: BOOK_OPTIONS }) } })).on("POST", /\/collection\/requests/, () =>
      refuse ? { status: 422, body: { error: "request_rejected", message: "Hardcover is not configured" } } : { status: 202, body: { account: ACCOUNT, outcome: "queued", book_types: ["ebook"], count: 1 } },
    );
    renderApp({ server, url: "/sub/preview/books/hardcover/12" });
    const series = await screen.findByRole("region", { name: "Books in The Expanse" });
    expect(within(series).getAllByRole("button").map((button) => [button.textContent, button.className, button.getAttribute("aria-disabled")])).toEqual([
      ["Request 1 book as ebooks", "button button--primary", null],
      ["Request 2 books as audiobooks", "button", null],
    ]);
    await userEvent.click(within(series).getByRole("button", { name: "Request 1 book as ebooks" }));
    await waitFor(() => expect(server.called("POST", /collection/)).toHaveLength(1));
    expect(server.called("POST", /collection/)[0]?.body).toEqual({ book_type: "ebook", items: ["hardcover:13"] });
    expect((await within(series).findByRole("status")).textContent).toStartWith("1 book queued as ebooks.");
    expect(within(series).getByRole("button", { name: "Request 0 books as ebooks" }).getAttribute("aria-disabled")).toBe("true");

    refuse = true;
    await userEvent.click(within(series).getByRole("checkbox", { name: "Caliban's War" }));
    await userEvent.click(within(series).getByRole("button", { name: "Request 2 books as audiobooks" }));
    await userEvent.click(within(series).getByRole("button", { name: "Yes, request 2" }));
    expect((await within(series).findByRole("alert")).textContent).toBe("Hardcover is not configured");
    await waitFor(() => expect(document.activeElement).toBe(within(series).getByRole("button", { name: "Request 2 books as audiobooks" })));
    expect(server.called("POST", /collection/)[1]?.body).toEqual({ book_type: "audiobook", items: ["hardcover:12", "hardcover:13"] });
  });

  test("requesting the title itself refreshes its series, so the title is no longer offered there", async () => {
    let requested = false;
    const current = () => comicBook({ formats: [{ book_type: "comicbook", state: requested ? "requested" : "requestable", publication: null, request: null }] });
    const server = seriesServer(comicBook(), () => ({ body: { account: ACCOUNT, collection: saga([{ ...issue(77), formats: [{ book_type: "comicbook", state: requested ? "requested" : "requestable" }] }, issue(2)]) } }))
      .on("GET", /\/api\/v1\/books\/comic_vine\/4000-77(\?|$)/, () => ({ body: { account: ACCOUNT, book: current() } }))
      .on("POST", /\/books\/comic_vine\/4000-77\/requests/, () => {
        requested = true;
        return { status: 201, body: { account: ACCOUNT, outcome: "created", results: [{ book_type: "comicbook", outcome: "created" }], book: current() } };
      });
    renderApp({ server, url: "/sub/preview/books/comic_vine/4000-77" });
    const series = await screen.findByRole("region", { name: "Issues in Saga" });
    expect(within(series).getByRole("checkbox", { name: "Saga - #77" })).toBeTruthy();
    await userEvent.click(within(screen.getByRole("region", { name: "On this server" })).getByRole("button", { name: "Request comic of Saga - #1" }));
    await waitFor(() => expect(server.called("GET", /collection/)).toHaveLength(2));
    await waitFor(() => expect(within(series).queryByRole("checkbox", { name: "Saga - #77" }) === null).toBe(true));
    expect(within(series).getByRole("button", { name: "Request 1 issue" })).toBeTruthy();
  });

  test("a series still loading when the title itself is requested is fetched again, so it never offers the requested title", async () => {
    let requested = false;
    const first = deferred<Answer>();
    let calls = 0;
    const listing = (): Answer => ({ body: { account: ACCOUNT, collection: saga([{ ...issue(77), formats: [{ book_type: "comicbook", state: requested ? "requested" : "requestable" }] }, issue(2)]) } });
    const current = () => comicBook({ formats: [{ book_type: "comicbook", state: requested ? "requested" : "requestable", publication: null, request: null }] });
    const server = seriesServer(comicBook(), () => (++calls === 1 ? first.promise : listing()))
      .on("GET", /\/api\/v1\/books\/comic_vine\/4000-77(\?|$)/, () => ({ body: { account: ACCOUNT, book: current() } }))
      .on("POST", /\/books\/comic_vine\/4000-77\/requests/, () => {
        requested = true;
        return { status: 201, body: { account: ACCOUNT, outcome: "created", results: [{ book_type: "comicbook", outcome: "created" }], book: current() } };
      });
    renderApp({ server, url: "/sub/preview/books/comic_vine/4000-77" });
    expect(await screen.findByText("Looking for the rest of this series…")).toBeTruthy();
    await userEvent.click(within(screen.getByRole("region", { name: "On this server" })).getByRole("button", { name: "Request comic of Saga - #1" }));
    await waitFor(() => expect(server.called("POST", /requests/)).toHaveLength(1));
    first.resolve({ body: { account: ACCOUNT, collection: saga([issue(77), issue(2)]) } });
    await waitFor(() => expect(server.called("GET", /collection/)).toHaveLength(2));
    const series = await screen.findByRole("region", { name: "Issues in Saga" });
    await waitFor(() => expect(within(series).queryByRole("checkbox", { name: "Saga - #77" }) === null).toBe(true));
    expect(within(series).getByRole("button", { name: "Request 1 issue" })).toBeTruthy();
  });

  test("a book with no series shows nothing, a work from another catalogue never asks, and an unreachable series leaves the page usable", async () => {
    const none = seriesServer(comicBook(), () => ({ body: { account: ACCOUNT, collection: null } }));
    renderApp({ server: none, url: "/sub/preview/books/comic_vine/4000-77" });
    await screen.findByRole("heading", { level: 1, name: "Saga - #1" });
    await waitFor(() => expect(none.called("GET", /collection/)).toHaveLength(1));
    await waitFor(() => expect(screen.queryByText("Looking for the rest of this series…") === null).toBe(true));
    expect(screen.queryByRole("region", { name: /in this series|Issues in/ })).toBeNull();
    cleanup();

    const openlibrary = seriesServer(comicBook({ id: "openlibrary:OL900W", formats: [] }), () => ({ body: { account: ACCOUNT, collection: null } }));
    renderApp({ server: openlibrary, url: "/sub/preview/books/openlibrary/OL900W" });
    await screen.findByRole("heading", { level: 1, name: "Saga - #1" });
    expect(openlibrary.called("GET", /collection/)).toHaveLength(0);
    cleanup();

    const slow = deferred<{ status?: number; body: unknown }>();
    let answer: () => { status?: number; body: unknown } | Promise<{ status?: number; body: unknown }> = () => slow.promise;
    const failing = seriesServer(comicBook(), () => answer());
    renderApp({ server: failing, url: "/sub/preview/books/comic_vine/4000-77" });
    expect(await screen.findByText("Looking for the rest of this series…")).toBeTruthy();
    slow.resolve({ status: 503, body: { error: "collection_unavailable" } });
    const failed = await screen.findByRole("region", { name: "In this series" });
    expect(within(failed).getByRole("alert").textContent).toBe("The rest of this series could not be loaded from Comic Vine. This page is not affected.");
    expect(screen.getByRole("region", { name: "On this server" })).toBeTruthy();
    answer = () => ({ body: { account: ACCOUNT, collection: saga([issue(1)]) } });
    await userEvent.click(within(failed).getByRole("button", { name: "Try again" }));
    expect(await screen.findByRole("region", { name: "Issues in Saga" })).toBeTruthy();
  });
});
