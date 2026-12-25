import { describe, expect, test } from "bun:test";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { LibraryManagement, PublicationDetail } from "../src/contract";
import { ACCOUNT, deferred, detail, page, renderApp, session, standardServer, summary } from "./helpers";
import { libraryServer, renderGo, signedIn } from "./go-helpers";

const LOCATION = "/library/ebooks/A. Reader/The Quiet Library/A Book.epub";
const REVISION = "a".repeat(64);
const CHANGED = "b".repeat(64);
const KEPT = "The book, its requests and their uploads were removed. The book's library files were kept on disk.";
const CHANGED_MESSAGE = "This book changed while it was being removed. Refresh the page and try again.";
const QUESTION = "Remove The Quiet Library from the library and keep its files?";
const ADMIN = { admin: { url: "/sub/admin" }, capabilities: { administrator: true, can_upload: true, single_sign_on: false, hardcover_personal_access: false } };

function management(revision = REVISION): LibraryManagement {
  return { file_location: LOCATION, attention: null, removal: { revision } };
}

function adminServer(publication: () => PublicationDetail) {
  return standardServer()
    .on("GET", /\/api\/v1\/session$/, () => ({ body: session(ADMIN) }))
    .on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: publication() } }));
}

function removals(server: ReturnType<typeof standardServer>) {
  return server.called("POST", /\/library\/7\/removal$/);
}

function detailReads(server: ReturnType<typeof standardServer>) {
  return server.called("GET", /\/api\/v1\/library\/7$/);
}

function removalSection() {
  return screen.getByRole("region", { name: "Remove from the library" });
}

async function askToRemove() {
  const user = userEvent.setup();
  await user.click(await screen.findByRole("button", { name: "Remove from library" }));
  return user;
}

describe("removing a book from the library on its details page", () => {
  test("a member has no removal and sends nothing", async () => {
    const server = standardServer().on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail() } }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await screen.findByRole("heading", { level: 1, name: "The Quiet Library" });
    expect(screen.queryByRole("region", { name: "Remove from the library" })).toBeNull();
    expect(screen.queryByRole("button", { name: /Remove/ })).toBeNull();
    expect(server.requests.filter((request) => request.method !== "GET")).toEqual([]);
  });

  test("the removal keeps the files, says so before asking and sends one write bound to the shown revision", async () => {
    const server = adminServer(() => detail({ management: management() })).on("POST", /\/library\/7\/removal$/, () => ({ body: { account: ACCOUNT, removal: { files: "kept", message: KEPT } } }));
    renderApp({ server, url: "/sub/preview/library/7", csrf: "csrf-remove" });
    await screen.findByRole("button", { name: "Remove from library" });
    expect(
      within(removalSection()).getByText("Removes The Quiet Library, its requests and their uploads from Shelfarr and stops their download client jobs. The book's library files stay on disk at the location shown above."),
    ).toBeTruthy();
    const user = await askToRemove();
    const group = within(removalSection()).getByRole("group", { name: QUESTION });
    expect(document.activeElement).toBe(within(group).getByText(QUESTION));
    expect(removals(server)).toEqual([]);

    await user.click(within(group).getByRole("button", { name: "Remove and keep files" }));

    const heading = await screen.findByRole("heading", { level: 1, name: "The Quiet Library was removed from the library" });
    expect(document.activeElement).toBe(heading);
    expect(screen.getByText(KEPT)).toBeTruthy();
    expect(screen.getByRole("link", { name: "Back to the library" }).getAttribute("href")).toBe("/sub/preview/library");
    expect(removals(server)).toHaveLength(1);
    expect(removals(server)[0]?.body).toEqual({ revision: REVISION });
    expect(removals(server)[0]?.headers["x-csrf-token"]).toBe("csrf-remove");
    expect(removals(server)[0]?.headers["x-shelfarr-account"]).toBe(ACCOUNT);
    expect(detailReads(server)).toHaveLength(1);
  });

  test("the removal offers no way to delete files and links nowhere else", async () => {
    const server = adminServer(() => detail({ management: management() }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await screen.findByRole("button", { name: "Remove from library" });
    expect(within(removalSection()).queryByRole("link")).toBeNull();
    expect(screen.queryByRole("checkbox")).toBeNull();
    expect(screen.queryByRole("button", { name: /delete/i })).toBeNull();
  });

  test("holding Enter on the removal opens the question without answering it", async () => {
    const server = adminServer(() => detail({ management: management() }));
    renderApp({ server, url: "/sub/preview/library/7" });
    const start = await screen.findByRole("button", { name: "Remove from library" });
    start.focus();
    const user = userEvent.setup();
    await user.keyboard("{Enter>4/}");
    expect(document.activeElement).toBe(within(removalSection()).getByText(QUESTION));
    expect(removals(server)).toEqual([]);
    await user.tab();
    expect(document.activeElement).toBe(within(removalSection()).getByRole("button", { name: "Remove and keep files" }));
  });

  test("an unconfirmed removal also refreshes the library list", async () => {
    const server = adminServer(() => detail({ management: management() })).on("POST", /\/library\/7\/removal$/, () => ({ status: 502, body: { error: "server_error" } }));
    renderApp({ server, url: "/sub/preview/library" });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("link", { name: "The Quiet Library" }));
    await user.click(await screen.findByRole("button", { name: "Remove from library" }));
    const listReads = server.called("GET", /\/api\/v1\/library(\?|$)/).length;
    await user.click(within(removalSection()).getByRole("button", { name: "Remove and keep files" }));
    await within(removalSection()).findByRole("alert");
    await user.click(screen.getByRole("button", { name: /Back to the library/ }));
    await waitFor(() => expect(server.called("GET", /\/api\/v1\/library(\?|$)/).length).toBeGreaterThan(listReads));
  });

  test("keeping the book returns focus to the removal and sends nothing", async () => {
    const server = adminServer(() => detail({ management: management() }));
    renderApp({ server, url: "/sub/preview/library/7" });
    const user = await askToRemove();
    await user.click(within(removalSection()).getByRole("button", { name: "Keep the book" }));
    expect(document.activeElement).toBe(within(removalSection()).getByRole("button", { name: "Remove from library" }));
    expect(within(removalSection()).queryByRole("group")).toBeNull();
    expect(removals(server)).toEqual([]);
  });

  test("a book that changed since it was shown is refused and the question closes on the reloaded book", async () => {
    let revision = REVISION;
    const server = adminServer(() => detail({ management: management(revision) })).on("POST", /\/library\/7\/removal$/, (request) =>
      (request.body as { revision: string }).revision === revision ? { body: { account: ACCOUNT, removal: { files: "kept", message: KEPT } } } : { status: 409, body: { error: "book_changed", message: CHANGED_MESSAGE } },
    );
    renderApp({ server, url: "/sub/preview/library/7" });
    const user = await askToRemove();
    revision = CHANGED;
    await user.click(within(removalSection()).getByRole("button", { name: "Remove and keep files" }));
    expect((await within(removalSection()).findByRole("alert")).textContent).toBe(CHANGED_MESSAGE);
    await waitFor(() => expect(within(removalSection()).queryByRole("group") === null).toBe(true));
    expect(detailReads(server)).toHaveLength(2);
    await user.click(within(removalSection()).getByRole("button", { name: "Remove from library" }));
    await user.click(within(removalSection()).getByRole("button", { name: "Remove and keep files" }));
    await screen.findByText(KEPT);
    expect(removals(server).map((request) => request.body)).toEqual([{ revision: REVISION }, { revision: CHANGED }]);
  });

  test("a removal the server refuses explains why and keeps the book", async () => {
    const server = adminServer(() => detail({ management: management() })).on("POST", /\/library\/7\/removal$/, () => ({
      status: 409,
      body: { error: "removal_blocked", message: "This request still has an active download. Wait for it to finish before removing it." },
    }));
    renderApp({ server, url: "/sub/preview/library/7" });
    const user = await askToRemove();
    await user.click(within(removalSection()).getByRole("button", { name: "Remove and keep files" }));
    expect((await within(removalSection()).findByRole("alert")).textContent).toBe("This request still has an active download. Wait for it to finish before removing it.");
    expect(screen.getByRole("heading", { level: 1, name: "The Quiet Library" })).toBeTruthy();
  });

  test("an unconfirmed removal says so and the reloaded page shows the book is gone", async () => {
    let gone = false;
    const server = standardServer()
      .on("GET", /\/api\/v1\/session$/, () => ({ body: session(ADMIN) }))
      .on("GET", /\/api\/v1\/library\/7$/, () => (gone ? { status: 404, body: { error: "not_found" } } : { body: { account: ACCOUNT, publication: detail({ management: management() }) } }))
      .on("POST", /\/library\/7\/removal$/, () => {
        gone = true;
        return { status: 502, body: { error: "server_error" } };
      });
    renderApp({ server, url: "/sub/preview/library/7" });
    const user = await askToRemove();
    await user.click(within(removalSection()).getByRole("button", { name: "Remove and keep files" }));
    await screen.findByRole("heading", { level: 1, name: "This book is no longer in your library" });
    expect(removals(server)).toHaveLength(1);
  });

  test("an unconfirmed removal of a book that is still there is reported beside the removal", async () => {
    const server = adminServer(() => detail({ management: management() })).on("POST", /\/library\/7\/removal$/, () => ({ status: 503, body: { error: "busy" } }));
    renderApp({ server, url: "/sub/preview/library/7" });
    const user = await askToRemove();
    await user.click(within(removalSection()).getByRole("button", { name: "Remove and keep files" }));
    expect((await within(removalSection()).findByRole("alert")).textContent).toBe("The server did not confirm the removal. The page now shows whether the book is still in the library.");
    await waitFor(() => expect(detailReads(server)).toHaveLength(2));
  });

  test("a second press while the removal is pending sends nothing more", async () => {
    const answer = deferred<{ body: unknown }>();
    const server = adminServer(() => detail({ management: management() })).on("POST", /\/library\/7\/removal$/, () => answer.promise);
    renderApp({ server, url: "/sub/preview/library/7" });
    const user = await askToRemove();
    await user.click(within(removalSection()).getByRole("button", { name: "Remove and keep files" }));
    const pending = await within(removalSection()).findByRole("button", { name: "Removing…" });
    expect(pending.getAttribute("aria-disabled")).toBe("true");
    await user.click(pending);
    await user.click(within(removalSection()).getByRole("button", { name: "Keep the book" }));
    expect(removals(server)).toHaveLength(1);
    answer.resolve({ body: { account: ACCOUNT, removal: { files: "kept", message: KEPT } } });
    await screen.findByText(KEPT);
    expect(removals(server)).toHaveLength(1);
  });

  test("an older management block without removal offers none", async () => {
    const server = adminServer(() => detail({ management: { file_location: LOCATION, attention: null } }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await screen.findByText(LOCATION);
    expect(screen.queryByRole("button", { name: "Remove from library" })).toBeNull();
  });

  test("the experimental Go server offers no removal or download", async () => {
    const server = libraryServer(() => signedIn()).on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail({ reader_url: "/read/7", management: management(), download_url: "/library/7/download" }) } }));
    renderGo({ server, view: "details", url: "/preview/library/7" });
    await screen.findByRole("heading", { level: 1, name: "The Quiet Library" });
    expect(screen.queryByRole("button", { name: "Remove from library" })).toBeNull();
    expect(screen.queryByRole("link", { name: /Download/ })).toBeNull();
  });
});

describe("downloading a book's files from its details page", () => {
  test("every account can download an available book through the classic address", async () => {
    const server = standardServer().on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail({ download_url: "/sub/library/7/download" }) } }));
    renderApp({ server, url: "/sub/preview/library/7" });
    const link = await screen.findByRole("link", { name: "Download of The Quiet Library" });
    expect(link.getAttribute("href")).toBe("/sub/library/7/download");
  });

  test("a book the reader cannot open still offers the classic download, and an older answer offers none", async () => {
    const unreadable = standardServer().on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail({ availability: "unavailable", files: [], download_url: "/sub/library/7/download" }) } }));
    const { view } = renderApp({ server: unreadable, url: "/sub/preview/library/7" });
    expect((await screen.findByRole("link", { name: "Download of The Quiet Library" })).getAttribute("href")).toBe("/sub/library/7/download");
    view.unmount();

    const older = standardServer().on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail() } }));
    renderApp({ server: older, url: "/sub/preview/library/7" });
    await screen.findByRole("table", { name: /Files stored for The Quiet Library/ });
    expect(screen.queryByRole("link", { name: /Download/ })).toBeNull();
  });
});

describe("a download that could not be prepared", () => {
  test("returns to the details page with an explanation and the download still offered", async () => {
    const server = standardServer().on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail({ download_url: "/sub/preview/library_files/7/download" }) } }));
    renderApp({ server, url: "/sub/preview/library/7?download=failed" });
    expect((await screen.findByRole("alert")).textContent).toBe(
      "The download could not be prepared. Try again shortly. If it keeps failing, the files may be missing on the server or too large to bundle.",
    );
    expect(screen.getByRole("link", { name: "Download of The Quiet Library" }).getAttribute("href")).toBe("/sub/preview/library_files/7/download");
  });

  test("the Go server ignores a Rails download-failure address", async () => {
    renderGo({ server: libraryServer(() => signedIn()), view: "details", url: "/preview/library/7?download=failed" });
    await screen.findByRole("heading", { level: 1, name: "The Quiet Library" });
    expect(screen.queryByText(/The download could not be prepared/)).toBeNull();
  });

  test("an ordinary visit or an unknown marker shows no failure", async () => {
    const server = standardServer().on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail() } }));
    renderApp({ server, url: "/sub/preview/library/7?download=whatever" });
    await screen.findByRole("heading", { level: 1, name: "The Quiet Library" });
    expect(screen.queryByRole("alert")).toBeNull();
  });
});

describe("the Audible source filter", () => {
  test("the source lives in the address, drives the request and hides the continue shelf", async () => {
    const server = standardServer()
      .on("GET", /\/api\/v1\/library(\?|$)/, () => ({ body: page([summary()]) }))
      .on("GET", /\/api\/v1\/continue/, () => ({ body: { account: ACCOUNT, items: [summary({ id: "8", title: "Half Read" })] } }));
    const { router } = renderApp({ server });
    await screen.findByRole("link", { name: "The Quiet Library" });
    await screen.findByRole("heading", { name: "Keep going" });
    const user = userEvent.setup();
    await user.selectOptions(screen.getByLabelText("Source"), "audible");
    await waitFor(() => expect(router.state.location.search).toEqual({ source: "audible" }));
    await waitFor(() => expect(server.called("GET", /\/library\?source=audible$/).length).toBeGreaterThan(0));
    expect(router.history.location.href).toBe("/sub/preview/library?source=audible");
    await waitFor(() => expect(screen.queryByRole("heading", { name: "Keep going" }) === null).toBe(true));
    expect(screen.queryByText(/Audible backup/)).toBeNull();

    await user.selectOptions(screen.getByLabelText("Source"), "");
    await waitFor(() => expect(router.state.location.search).toEqual({}));
  });

  test("an administrator filtering by Audible is pointed to the titles not on the server yet", async () => {
    const server = standardServer()
      .on("GET", /\/api\/v1\/session$/, () => ({ body: session(ADMIN) }))
      .on("GET", /\/api\/v1\/library(\?|$)/, () => ({ body: page([summary()]) }));
    renderApp({ server, url: "/sub/preview/library?source=audible&q=dune" });
    const link = await screen.findByRole("link", { name: "Audible backup" });
    expect(link.getAttribute("href")).toBe("/sub/preview/server/library?audible_q=dune#audible-catalogue");
    expect((screen.getByLabelText("Source") as HTMLSelectElement).value).toBe("audible");
    expect(server.called("GET", /\/library\?/)[0]?.path).toBe("/sub/preview/api/v1/library?q=dune&source=audible");
  });

  test("an unknown source is ignored and the Go server has no source choice", async () => {
    const server = standardServer().on("GET", /\/api\/v1\/library(\?|$)/, () => ({ body: page([summary()]) }));
    const { view } = renderApp({ server, url: "/sub/preview/library?source=kindle" });
    await screen.findByRole("link", { name: "The Quiet Library" });
    expect(server.called("GET", /\/library\?/)).toHaveLength(0);
    expect(server.called("GET", /\/library$/).length).toBeGreaterThan(0);
    view.unmount();

    const go = libraryServer(() => signedIn());
    renderGo({ server: go, url: "/preview/library?source=audible" });
    await screen.findByRole("link", { name: "The Quiet Library" });
    expect(screen.queryByLabelText("Source")).toBeNull();
    expect(go.called("GET", /source=/)).toEqual([]);
    expect(go.called("GET", /\/api\/v1\/continue/).length).toBeGreaterThan(0);
  });
});
