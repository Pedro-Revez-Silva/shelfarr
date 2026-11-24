import { describe, expect, test } from "bun:test";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { LibraryManagement, PublicationDetail } from "../src/contract";
import { ACCOUNT, deferred, detail, renderApp, session, standardServer } from "./helpers";
import { libraryServer, renderGo, signedIn } from "./go-helpers";

const REVISION = "0123456789abcdef0123456789abcdef";
const LOCATION = "/library/ebooks/A. Reader/The Quiet Library/A Book.epub";

function management(overrides: Partial<LibraryManagement> = {}): LibraryManagement {
  return { revision: REVISION, file_location: LOCATION, attention: null, removal: { requests: 2, library_platform: null }, ...overrides };
}

function adminServer(publication: () => PublicationDetail) {
  return standardServer()
    .on("GET", /\/api\/v1\/session$/, () => ({ body: session({ admin: { url: "/sub/admin" }, capabilities: { administrator: true, can_upload: true, single_sign_on: false, hardcover_personal_access: false } }) }))
    .on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: publication() } }));
}

function writes(server: ReturnType<typeof standardServer>) {
  return server.requests.filter((request) => request.method !== "GET");
}

function files() {
  return screen.getByRole("region", { name: "Files on the server" });
}

async function openRemoval() {
  const user = userEvent.setup();
  await user.click(await screen.findByRole("button", { name: /^Remove from the library/ }));
  return { user, group: screen.getByRole("group", { name: "Remove “The Quiet Library” from the library?" }) };
}

describe("library file management on the details page", () => {
  test("a member sees the files and none of the administrator's location, retry or removal", async () => {
    const server = standardServer().on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail() } }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await screen.findByRole("table", { name: /Files stored for The Quiet Library/ });
    expect(screen.queryByText("Location on disk")).toBeNull();
    expect(screen.queryByRole("button", { name: /Remove from the library|Retry post-processing/ })).toBeNull();
    expect(screen.queryByText(LOCATION)).toBeNull();
  });

  test("an administrator sees where the file is and the attention the classic page showed, even when the files are unavailable", async () => {
    const server = adminServer(() => detail({ availability: "unavailable", files: [], management: management({ attention: { issue: "Post-processing failed: the folder could not be written", retryable: false } }) }));
    renderApp({ server, url: "/sub/preview/library/7" });
    const files = await screen.findByRole("region", { name: "Files on the server" });
    expect(within(files).queryByRole("table")).toBeNull();
    expect(within(files).getByText(LOCATION).tagName).toBe("CODE");
    const attention = within(files).getByRole("region", { name: "Needs attention" });
    expect(within(attention).getByText("Post-processing failed: the folder could not be written")).toBeTruthy();
    expect(within(attention).queryByRole("button")).toBeNull();
    expect(within(attention).getByText(/nothing to retry here/)).toBeTruthy();
    expect(writes(server)).toEqual([]);
  });

  test("retry sends one account-bound write, reports the server's outcome and re-reads the book", async () => {
    let current = detail({ management: management({ attention: { issue: "Post-processing failed", retryable: true } }) });
    const server = adminServer(() => current).on("POST", /\/library\/7\/retry_post_processing$/, () => {
      current = detail({ management: management() });
      return { body: { account: ACCOUNT, retry: { outcome: "queued", message: "Post-processing has been queued for retry." } } };
    });
    renderApp({ server, url: "/sub/preview/library/7", csrf: "csrf-retry" });
    await userEvent.setup().click(await screen.findByRole("button", { name: "Retry post-processing" }));
    await waitFor(() => expect(within(files()).getByRole("status").textContent).toBe("Post-processing has been queued for retry."));
    await waitFor(() => expect(screen.queryByRole("region", { name: "Needs attention" })).toBeNull());
    expect(within(files()).getByRole("status").textContent).toBe("Post-processing has been queued for retry.");
    expect(writes(server)).toHaveLength(1);
    expect(writes(server)[0]).toMatchObject({ path: "/sub/preview/api/v1/library/7/retry_post_processing", body: {} });
    expect(writes(server)[0]?.headers["x-csrf-token"]).toBe("csrf-retry");
    expect(writes(server)[0]?.headers["x-shelfarr-account"]).toBe(ACCOUNT);
  });

  test("a refused retry explains why and keeps the attention", async () => {
    const server = adminServer(() => detail({ management: management({ attention: { issue: "Post-processing failed", retryable: true } }) })).on("POST", /retry_post_processing$/, () => ({
      status: 409,
      body: { error: "cannot_retry", message: "This book has no post-processing that can be retried now." },
    }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await userEvent.setup().click(await screen.findByRole("button", { name: "Retry post-processing" }));
    expect((await screen.findByRole("alert")).textContent).toBe("This book has no post-processing that can be retried now.");
    expect(screen.getByRole("region", { name: "Needs attention" })).toBeTruthy();
  });

  test("removing only the record says the files stay, sends delete_files false with the revision it showed, and confirms in place", async () => {
    const server = adminServer(() => detail({ management: management() })).on("POST", /\/library\/7\/remove$/, () => ({ body: { account: ACCOUNT, removed: { id: "7", files_deleted: false } } }));
    renderApp({ server, url: "/sub/preview/library/7", csrf: "csrf-remove" });
    const { user, group } = await openRemoval();
    expect(within(group).getByText("The book leaves everyone's library. Its 2 requests are removed too, and any download-client jobs for them are stopped.")).toBeTruthy();
    const files = within(group).getByRole("checkbox", { name: "Also delete its files from disk" }) as HTMLInputElement;
    expect(files.checked).toBe(false);
    expect(within(group).getByText("Only the library record is removed. The files stay on disk at the location above.")).toBeTruthy();
    expect(document.activeElement).toBe(within(group).getByRole("button", { name: "Keep it" }));
    expect(writes(server)).toEqual([]);
    await user.click(within(group).getByRole("button", { name: "Yes, remove it" }));
    const removed = await screen.findByRole("heading", { level: 1, name: "“The Quiet Library” was removed from the library" });
    await waitFor(() => expect(document.activeElement).toBe(removed));
    expect(screen.getByText("Its files were kept on disk.")).toBeTruthy();
    expect(screen.getByRole("link", { name: "Back to the library" }).getAttribute("href")).toBe("/sub/preview/library");
    expect(writes(server)).toHaveLength(1);
    expect(writes(server)[0]).toMatchObject({ path: "/sub/preview/api/v1/library/7/remove", body: { expected_revision: REVISION, delete_files: false } });
    expect(writes(server)[0]?.headers["x-csrf-token"]).toBe("csrf-remove");
    expect(server.requests.filter((request) => request.method === "GET" && /library\/7$/.test(request.path))).toHaveLength(1);
  });

  test("choosing to delete the files changes the consequence and the button and sends delete_files true", async () => {
    const server = adminServer(() => detail({ management: management({ removal: { requests: 1, library_platform: "Audiobookshelf" } }) })).on("POST", /\/library\/7\/remove$/, () => ({
      body: { account: ACCOUNT, removed: { id: "7", files_deleted: true } },
    }));
    renderApp({ server, url: "/sub/preview/library/7" });
    const { user, group } = await openRemoval();
    expect(within(group).getByText("The book leaves everyone's library. Its request is removed too, and any download-client job for it is stopped.")).toBeTruthy();
    expect(within(group).getByText("Only the library record is removed. The files stay on disk at the location above and in Audiobookshelf.")).toBeTruthy();
    await user.click(within(group).getByRole("checkbox", { name: "Also delete its files from disk and from Audiobookshelf" }));
    expect(
      within(group).getByText(
        "Shelfarr deletes the files at the location above and asks Audiobookshelf to remove the item. Files outside the library folders are never deleted; if the files can't be removed safely, the book stays in the library.",
      ),
    ).toBeTruthy();
    expect(within(group).queryByRole("button", { name: "Yes, remove it" })).toBeNull();
    await user.click(within(group).getByRole("button", { name: "Yes, remove it and delete its files" }));
    await screen.findByText("Its files were deleted from disk.");
    expect(writes(server).map((request) => request.body)).toEqual([{ expected_revision: REVISION, delete_files: true }]);
  });

  test("Keep it closes the question, forgets the choice and returns focus without writing", async () => {
    const server = adminServer(() => detail({ management: management({ removal: { requests: 0, library_platform: null } }) }));
    renderApp({ server, url: "/sub/preview/library/7" });
    const { user, group } = await openRemoval();
    expect(within(group).getByText("The book leaves everyone's library.").tagName).toBe("P");
    await user.click(within(group).getByRole("checkbox", { name: "Also delete its files from disk" }));
    await user.click(within(group).getByRole("button", { name: "Keep it" }));
    const ask = screen.getByRole("button", { name: /^Remove from the library/ });
    await waitFor(() => expect(document.activeElement).toBe(ask));
    const again = (await openRemoval()).group;
    expect((within(again).getByRole("checkbox") as HTMLInputElement).checked).toBe(false);
    expect(writes(server)).toEqual([]);
  });

  test("a change on the server while deciding withdraws the question and the file choice", async () => {
    let current = detail({ management: management() });
    const server = adminServer(() => current);
    const { services } = renderApp({ server, url: "/sub/preview/library/7" });
    const { user, group } = await openRemoval();
    await user.click(within(group).getByRole("checkbox", { name: "Also delete its files from disk" }));
    current = detail({ management: management({ revision: "f".repeat(32), removal: { requests: 3, library_platform: null } }) });
    await services.queryClient.invalidateQueries({ queryKey: services.keys.publication("7") });
    await waitFor(() => expect(within(files()).getByRole("status").textContent).toBe("This book changed while you were deciding. Check what removing it does now and ask again."));
    expect(screen.queryByRole("group")).toBeNull();
    const again = (await openRemoval()).group;
    expect(within(again).getByText(/Its 3 requests are removed too/)).toBeTruthy();
    expect((within(again).getByRole("checkbox") as HTMLInputElement).checked).toBe(false);
    expect(writes(server)).toEqual([]);
  });

  test("a stale removal is refused with the server's reason and the book is read again", async () => {
    let current = detail({ management: management() });
    const server = adminServer(() => current).on("POST", /remove$/, () => {
      current = detail({ management: management({ revision: "e".repeat(32), removal: { requests: 3, library_platform: null } }) });
      return { status: 409, body: { error: "library_changed", message: "This book changed since the page was read. The page now shows it as it is; check what removing it does and choose again." } };
    });
    renderApp({ server, url: "/sub/preview/library/7" });
    const { user, group } = await openRemoval();
    await user.click(within(group).getByRole("button", { name: "Yes, remove it" }));
    expect((await screen.findByRole("alert")).textContent).toBe("This book changed since the page was read. The page now shows it as it is; check what removing it does and choose again.");
    await waitFor(() => expect(screen.queryByRole("group")).toBeNull());
    expect(within(files()).queryByRole("status")).toBeNull();
    expect(screen.getByRole("heading", { level: 1, name: "The Quiet Library" })).toBeTruthy();
    expect((await openRemoval()).group.textContent).toContain("Its 3 requests are removed too");
  });

  test("files that cannot be removed safely keep the book, and a book removed elsewhere says so", async () => {
    let answer: { status: number; body: unknown } = { status: 409, body: { error: "cannot_remove", message: "Shelfarr could not safely remove this book's files. The library record was kept." } };
    const server = adminServer(() => detail({ management: management() })).on("POST", /remove$/, () => answer);
    renderApp({ server, url: "/sub/preview/library/7" });
    const { user, group } = await openRemoval();
    await user.click(within(group).getByRole("checkbox"));
    await user.click(within(group).getByRole("button", { name: "Yes, remove it and delete its files" }));
    expect((await screen.findByRole("alert")).textContent).toBe("Shelfarr could not safely remove this book's files. The library record was kept.");
    expect(screen.getByRole("heading", { level: 1, name: "The Quiet Library" })).toBeTruthy();

    answer = { status: 404, body: { error: "not_found" } };
    const stillAsking = screen.getByRole("group", { name: "Remove “The Quiet Library” from the library?" });
    await user.click(within(stillAsking).getByRole("checkbox"));
    await user.click(within(stillAsking).getByRole("button", { name: "Yes, remove it" }));
    expect((await screen.findByRole("alert")).textContent).toBe("This book is no longer in the library, or this account can no longer manage it. The page now shows what this account can see.");
  });

  test("a second click while the removal is pending sends nothing more, and a late answer after leaving is not shown", async () => {
    const gate = deferred<void>();
    const server = adminServer(() => detail({ management: management() })).on("POST", /remove$/, async () => {
      await gate.promise;
      return { body: { account: ACCOUNT, removed: { id: "7", files_deleted: false } } };
    });
    const { router } = renderApp({ server, url: "/sub/preview/library/7" });
    const { user, group } = await openRemoval();
    const confirm = within(group).getByRole("button", { name: "Yes, remove it" });
    await user.click(confirm);
    expect(confirm.textContent).toBe("Removing…");
    expect(confirm.getAttribute("aria-disabled")).toBe("true");
    await user.click(confirm);
    expect(writes(server)).toHaveLength(1);
    await router.navigate({ to: "/library" });
    await screen.findByRole("heading", { level: 1, name: "Library" });
    gate.resolve();
    await new Promise((resolve) => setTimeout(resolve, 50));
    expect(screen.queryByText(/was removed from the library/)).toBeNull();
  });

  test("an unconfirmed removal stays pending until the book has been read again", async () => {
    const reread = deferred<void>();
    let reads = 0;
    const server = standardServer()
      .on("GET", /\/api\/v1\/session$/, () => ({ body: session({ admin: { url: "/sub/admin" } }) }))
      .on("GET", /\/api\/v1\/library\/7$/, async () => {
        reads += 1;
        if (reads === 1) return { body: { account: ACCOUNT, publication: detail({ management: management() }) } };
        await reread.promise;
        return { body: { account: ACCOUNT, publication: detail({ management: management({ revision: "d".repeat(32) }) }) } };
      })
      .on("POST", /remove$/, () => {
        throw new TypeError("Failed to fetch");
      });
    renderApp({ server, url: "/sub/preview/library/7" });
    const { user, group } = await openRemoval();
    await user.click(within(group).getByRole("checkbox"));
    const confirm = within(group).getByRole("button", { name: "Yes, remove it and delete its files" });
    await user.click(confirm);
    await waitFor(() => expect(reads).toBe(2));
    expect(confirm.textContent).toBe("Removing…");
    expect(confirm.getAttribute("aria-disabled")).toBe("true");
    await user.click(confirm);
    expect(writes(server)).toHaveLength(1);
    reread.resolve();
    expect((await screen.findByRole("alert")).textContent).toBe("The server did not confirm this. The page now shows the current state; try again only if nothing changed.");
    await waitFor(() => expect(screen.queryByRole("group")).toBeNull());
    expect(writes(server)).toHaveLength(1);
  });

  test("the experimental Go server shows no management even if a publication carries it", async () => {
    const server = libraryServer(() => signedIn()).on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail({ reader_url: "/read/7", management: management() }) } }));
    renderGo({ server, view: "details", url: "/preview/library/7" });
    await screen.findByRole("heading", { level: 1, name: "The Quiet Library" });
    expect(screen.queryByText("Location on disk")).toBeNull();
    expect(screen.queryByRole("button", { name: /Remove from the library|Retry post-processing/ })).toBeNull();
  });

  test("an older or malformed management block is ignored rather than breaking the page", async () => {
    const server = adminServer(() => ({ ...detail(), management: { revision: "short", file_location: LOCATION } }) as unknown as PublicationDetail);
    renderApp({ server, url: "/sub/preview/library/7" });
    await screen.findByRole("table", { name: /Files stored for The Quiet Library/ });
    expect(screen.queryByText("Location on disk")).toBeNull();
  });
});
