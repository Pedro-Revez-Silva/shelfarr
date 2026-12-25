import { afterEach, describe, expect, test } from "bun:test";
import { act, cleanup, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { requestListSchema, type RequestBulkAnswer, type RequestList, type RequestSummary } from "../src/contract";
import { ACCOUNT, FakeServer, page, renderApp, session, summary } from "./helpers";

afterEach(cleanup);

function request(overrides: Partial<RequestSummary> = {}): RequestSummary {
  return {
    id: "7",
    status: "not_found",
    attention_needed: true,
    title: "The Dispossessed",
    author: "Ursula K. Le Guin",
    book_type: "ebook",
    cover: { url: null, style: "moss" },
    download_percent: null,
    created_at: "2026-11-20T08:00:00.000Z",
    updated_at: "2026-11-20T08:00:00.123Z",
    completed_at: null,
    next_retry_at: null,
    library: null,
    book_page: null,
    ...overrides,
  };
}

const attentionRows = [
  request({ id: "7", requested_by: { name: "Rae", self: false }, library_match: { confidence: "likely", library_id: "lib-ebooks" }, bulk: { retry: true, cancel: true, revision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" } }),
  request({ id: "8", title: "Middlemarch", book_type: "audiobook", requested_by: { name: "Rae", self: false }, library_match: { confidence: "possible", library_id: "lib-audio" }, bulk: { retry: true, cancel: false, revision: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" } }),
  request({ id: "9", title: "Kindred", updated_at: "2026-11-21T09:30:00.456Z", requested_by: { name: "Sam", self: false }, library_match: null, bulk: { retry: true, cancel: true, revision: "cccccccccccccccccccccccccccccccc" } }),
];

function list(items: RequestSummary[], overrides: Partial<RequestList> = {}): RequestList {
  return { account: ACCOUNT, scope: "all", filter: { status: null, attention: true, q: null }, counts: { attention: items.length, active: 0 }, page: 1, per_page: 25, total: items.length, total_pages: 1, items, ...overrides };
}

function adminServer(listed: () => RequestList, admin: () => boolean = () => true): FakeServer {
  return new FakeServer()
    .on("GET", /\/api\/v1\/session$/, () => ({ body: session(admin() ? { admin: { url: "/sub/admin" } } : {}) }))
    .on("GET", /\/api\/v1\/continue/, () => ({ body: { account: ACCOUNT, items: [] } }))
    .on("GET", /\/api\/v1\/library(\?|$)/, () => ({ body: page([summary()]) }))
    .on("GET", /\/api\/v1\/requests(\?|$)/, () => ({ body: listed() }));
}

function answer(action: RequestBulkAnswer["action"], results: RequestBulkAnswer["results"]): RequestBulkAnswer {
  return { account: ACCOUNT, action, results };
}

const ATTENTION = "/sub/preview/requests?attention=true";

describe("the unified Requests list for administrators", () => {
  test("a member's list may not describe the server's library or offer bulk actions, and an unreadable match is dropped", () => {
    const own = (item: RequestSummary, extra: Partial<RequestList> = {}) => requestListSchema.safeParse(list([item], { scope: "own", ...extra }));
    const plain = request();
    expect(own(plain).success).toBe(true);
    expect(own(request({ library_match: { confidence: "likely", library_id: "lib-ebooks" } })).success).toBe(false);
    expect(own(request({ library_match: null })).success).toBe(false);
    expect(own(request({ bulk: { retry: true, cancel: true, revision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" } })).success).toBe(false);
    expect(own(plain, { bulk: { retry_all: 1 } }).success).toBe(false);
    const odd = { ...list([plain]), items: [{ ...plain, library_match: { confidence: "certain", library_id: 5 } }] };
    expect(requestListSchema.parse(odd).items[0]?.library_match).toBeNull();
  });

  test("each request shows the classic library match for its own format, with where it was found", async () => {
    renderApp({ server: adminServer(() => list(attentionRows)), url: ATTENTION });
    const first = await screen.findByRole("article", { name: "The Dispossessed" });
    expect(within(first).getByText(/In Library/).textContent).toBe("✓ In LibraryFound in lib-ebooks");
    const second = screen.getByRole("article", { name: "Middlemarch" });
    expect(within(second).getByText(/Possibly in Library/).textContent).toBe("ⓘ Possibly in LibraryPossible match in lib-audio");
    expect(within(screen.getByRole("article", { name: "Kindred" })).queryByText(/in Library/i)).toBeNull();
  });

  test("a list without the bulk offer, as a member, the Go server or another filter gets it, shows no selection or bulk buttons", async () => {
    const plain = attentionRows.map(({ bulk: _bulk, library_match: _match, requested_by: _by, ...rest }) => rest);
    renderApp({ server: adminServer(() => list(plain, { scope: "own" }), () => false), url: ATTENTION });
    await screen.findByRole("article", { name: "The Dispossessed" });
    expect(screen.queryByRole("checkbox")).toBeNull();
    expect(screen.queryByRole("group", { name: "Bulk actions" })).toBeNull();
    expect(screen.queryByText(/in Library/i)).toBeNull();
  });

  test("retrying selected requests sends what the page showed and reports every row, including ones that changed or vanished", async () => {
    let listed = list(attentionRows, { bulk: { retry_all: 3 } });
    const server = adminServer(() => listed).on("POST", /\/api\/v1\/requests\/bulk\/retry$/, () => {
      listed = list([attentionRows[1]!], { bulk: { retry_all: 1 } });
      return {
        body: answer("retry", [
          { id: "7", title: "The Dispossessed", book_type: "ebook", outcome: "done" },
          { id: "9", title: "Kindred", book_type: "ebook", outcome: "changed", message: "This request changed after the page was read, so it was left as it is now." },
        ]),
      };
    });
    renderApp({ server, url: ATTENTION });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Select The Dispossessed (Ebook), requested by Rae, request 7" }));
    await user.click(screen.getByRole("checkbox", { name: "Select Kindred (Ebook), requested by Sam, request 9" }));
    expect(screen.getByText("2 requests selected on this page: 2 can be retried, 2 can be cancelled.")).toBeTruthy();
    expect((screen.getByRole("checkbox", { name: "Select every request on this page (3)" }) as HTMLInputElement).indeterminate).toBe(true);

    await user.click(screen.getByRole("button", { name: "Retry selected (2)" }));
    const status = await screen.findByText("Retried 1 of 2 requests selected.");
    const report = status.closest("[role=status]") as HTMLElement;
    expect(within(report).getAllByRole("listitem").map((item) => item.textContent)).toEqual([
      "Retried: The Dispossessed (Ebook), request 7",
      "Left as it is: Kindred (Ebook), request 9 This request changed after the page was read, so it was left as it is now.",
    ]);
    expect(server.called("POST", /bulk\/retry$/).map((call) => call.body)).toEqual([
      {
        requests: [
          { id: "7", revision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
          { id: "9", revision: "cccccccccccccccccccccccccccccccc" },
        ],
      },
    ]);
    await waitFor(() => expect(screen.queryByRole("article", { name: "The Dispossessed" }) === null).toBe(true));
    expect(screen.getByText("No requests selected.")).toBeTruthy();
    expect(screen.getByText("Retried 1 of 2 requests selected.")).toBeTruthy();
  });

  test("cancelling asks first, names the requests it reaches, and reports the model's refusal for a row", async () => {
    const server = adminServer(() => list(attentionRows, { bulk: { retry_all: 3 } })).on("POST", /\/api\/v1\/requests\/bulk\/cancel$/, () => ({
      body: answer("cancel", [
        { id: "7", title: "The Dispossessed", book_type: "ebook", outcome: "done" },
        { id: "9", title: "Kindred", book_type: "ebook", outcome: "refused", message: "This request is being finished on the server and can't be cancelled now." },
      ]),
    }));
    renderApp({ server, url: ATTENTION });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Select every request on this page (3)" }));
    expect(screen.getByText("3 requests selected on this page: 3 can be retried, 2 can be cancelled.")).toBeTruthy();

    await user.click(screen.getByRole("button", { name: "Cancel selected (2)" }));
    const question = screen.getByRole("group", { name: "Cancel 2 requests?" });
    expect(within(question).getAllByRole("listitem").map((item) => item.textContent)).toEqual(["The Dispossessed (Ebook), requested by Rae, request 7", "Kindred (Ebook), requested by Sam, request 9"]);
    expect(within(question).getByText(/asks the download client to remove it and its files/)).toBeTruthy();
    expect(document.activeElement).toBe(within(question).getByRole("button", { name: "Keep them" }));
    await user.click(within(question).getByRole("button", { name: "Keep them" }));
    expect(server.called("POST", /bulk\/cancel$/)).toEqual([]);
    expect(document.activeElement).toBe(screen.getByRole("button", { name: "Cancel selected (2)" }));

    await user.click(screen.getByRole("button", { name: "Cancel selected (2)" }));
    await user.click(screen.getByRole("button", { name: "Yes, cancel 2 requests" }));
    expect(await screen.findByText("Cancelled 1 of 2 requests selected.")).toBeTruthy();
    expect(screen.getByText("Not cancelled", { exact: false }).closest("li")?.textContent).toBe("Not cancelled: Kindred (Ebook), request 9 This request is being finished on the server and can't be cancelled now.");
    expect(server.called("POST", /bulk\/cancel$/).map((call) => call.body)).toEqual([
      {
        requests: [
          { id: "7", revision: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" },
          { id: "9", revision: "cccccccccccccccccccccccccccccccc" },
        ],
      },
    ]);
  });

  test("a refresh that changes a selected row while the cancel question is open withdraws the question and sends nothing", async () => {
    let listed = list(attentionRows, { bulk: { retry_all: 3 } });
    const server = adminServer(() => listed);
    const { services } = renderApp({ server, url: ATTENTION });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Select Kindred (Ebook), requested by Sam, request 9" }));
    await user.click(screen.getByRole("button", { name: "Cancel selected (1)" }));
    expect(screen.getByRole("group", { name: "Cancel 1 request?" })).toBeTruthy();

    listed = list([attentionRows[0]!, attentionRows[1]!, request({ ...attentionRows[2]!, status: "downloading", bulk: { retry: true, cancel: true, revision: "d".repeat(32) } })], { bulk: { retry_all: 3 } });
    await act(async () => services.queryClient.invalidateQueries({ queryKey: services.keys.requestsAll }));
    expect(await screen.findByText("The requests changed while you were deciding, so nothing was sent. Check them and ask again.", {}, { timeout: 3000 })).toBeTruthy();
    expect(screen.queryByRole("group", { name: "Cancel 1 request?" })).toBeNull();
    expect(server.called("POST", /bulk\/cancel$/)).toEqual([]);
    expect(screen.getByRole("button", { name: "Cancel selected (1)" })).toBeTruthy();
  });

  test("two requests with the same title are told apart by their format and number when choosing and in the report", async () => {
    const twins = [request({ id: "7", title: "Dune", book_type: "ebook", bulk: { retry: true, cancel: true, revision: "a".repeat(32) } }), request({ id: "8", title: "Dune", book_type: "audiobook", bulk: { retry: true, cancel: true, revision: "b".repeat(32) } })];
    const server = adminServer(() => list(twins, { bulk: { retry_all: 2 } })).on("POST", /\/api\/v1\/requests\/bulk\/cancel$/, () => ({
      body: answer("cancel", [
        { id: "7", title: "Dune", book_type: "ebook", outcome: "done" },
        { id: "8", title: "Dune", book_type: "audiobook", outcome: "refused", message: "Cannot cancel request in completed status" },
      ]),
    }));
    renderApp({ server, url: ATTENTION });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Select Dune (Ebook), request 7" }));
    await user.click(screen.getByRole("checkbox", { name: "Select Dune (Audiobook), request 8" }));
    await user.click(screen.getByRole("button", { name: "Cancel selected (2)" }));
    expect(within(screen.getByRole("group", { name: "Cancel 2 requests?" })).getAllByRole("listitem").map((item) => item.textContent)).toEqual(["Dune (Ebook), request 7", "Dune (Audiobook), request 8"]);
    await user.click(screen.getByRole("button", { name: "Yes, cancel 2 requests" }));
    const status = await screen.findByText("Cancelled 1 of 2 requests selected.");
    expect(within(status.closest("[role=status]") as HTMLElement).getAllByRole("listitem").map((item) => item.textContent)).toEqual(["Cancelled: Dune (Ebook), request 7", "Not cancelled: Dune (Audiobook), request 8 Cannot cancel request in completed status"]);
  });

  test("retry all says it reaches every page and requests a search hides, and asks before sending", async () => {
    const server = adminServer(() => list([attentionRows[0]!], { filter: { status: null, attention: true, q: "dis" }, bulk: { retry_all: 4 } })).on("POST", /\/api\/v1\/requests\/bulk\/retry_all$/, () => ({
      body: answer("retry_all", [
        { id: "7", title: "The Dispossessed", book_type: "ebook", outcome: "done" },
        { id: "11", title: "Beloved", book_type: "audiobook", requested_by: "Rae", outcome: "done", message: "The retry could not be queued now. Shelfarr kept its recovery claim and will retry by itself." },
        { id: "12", title: "Emma", outcome: "failed", message: "This request could not be changed. Nothing was changed for it; try again." },
        { id: "13", outcome: "missing", message: "This request no longer exists." },
        { id: "14", title: "Dune", book_type: "ebook", outcome: "unconfirmed", message: "Shelfarr could not finish this request's step, and the request is no longer as the page showed it. Open it to check where it is." },
      ]),
    }));
    renderApp({ server, url: `${ATTENTION}&q=dis` });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("button", { name: "Retry all eligible (4)" }));
    const question = screen.getByRole("group", { name: "Retry 4 requests that need attention?" });
    expect(within(question).getByText(/on every page, including those your search hides/)).toBeTruthy();
    expect(server.called("POST", /bulk\/retry_all$/)).toEqual([]);
    await user.click(within(question).getByRole("button", { name: "Yes, retry 4 requests" }));
    const status = await screen.findByText("Retried 2 of 5 requests that needed attention.");
    expect(within(status.closest("[role=status]") as HTMLElement).getAllByRole("listitem").map((item) => item.textContent)).toEqual([
      "Retried: The Dispossessed (Ebook), request 7",
      "Retried: Beloved (Audiobook), requested by Rae, request 11 The retry could not be queued now. Shelfarr kept its recovery claim and will retry by itself.",
      "Not changed: Emma, request 12 This request could not be changed. Nothing was changed for it; try again.",
      "No longer exists: Request 13 This request no longer exists.",
      "Not finished: Dune (Ebook), request 14 Shelfarr could not finish this request's step, and the request is no longer as the page showed it. Open it to check where it is.",
    ]);
    expect(screen.getByRole("link", { name: "Beloved (Audiobook), requested by Rae, request 11" }).getAttribute("href")).toBe("/sub/preview/requests/11");
    expect(server.called("POST", /bulk\/retry_all$/).map((call) => call.body)).toEqual([{}]);
  });

  test("an answer that never arrives says the outcome is unknown and reads the list again", async () => {
    const server = adminServer(() => list(attentionRows, { bulk: { retry_all: 3 } })).on("POST", /\/api\/v1\/requests\/bulk\/retry$/, () => ({ status: 502, body: { error: "bad_gateway" } }));
    renderApp({ server, url: ATTENTION });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Select Kindred (Ebook), requested by Sam, request 9" }));
    const reads = server.called("GET", /\/api\/v1\/requests\?/).length;
    await user.click(screen.getByRole("button", { name: "Retry selected (1)" }));
    expect((await screen.findByRole("alert")).textContent).toBe("The server did not confirm this. The page now shows the current state; try again only if nothing changed.");
    await waitFor(() => expect(server.called("GET", /\/api\/v1\/requests\?/).length).toBeGreaterThan(reads));
  });

  test("an administrator demoted while the page was open is locked out instead of acting or keeping the list on screen", async () => {
    let admin = true;
    const server = adminServer(() => list(attentionRows, { bulk: { retry_all: 3 } }), () => admin).on("POST", /\/api\/v1\/requests\/bulk\/cancel$/, () => {
      admin = false;
      return { status: 404, body: { error: "not_found" } };
    });
    const { services } = renderApp({ server, url: ATTENTION });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("checkbox", { name: "Select Kindred (Ebook), requested by Sam, request 9" }));
    await user.click(screen.getByRole("button", { name: "Cancel selected (1)" }));
    await user.click(screen.getByRole("button", { name: "Yes, cancel 1 request" }));
    await act(async () => services.revalidate());
    await waitFor(() => expect(services.guard.getState().status).toBe("access_changed"));
    await waitFor(() => expect(screen.queryByRole("article", { name: "Kindred" }) === null).toBe(true));
  }, 15000);
});
