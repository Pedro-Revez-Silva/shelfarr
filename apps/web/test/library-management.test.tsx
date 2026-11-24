import { describe, expect, test } from "bun:test";
import { screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { LibraryManagement, PublicationDetail } from "../src/contract";
import { ACCOUNT, deferred, detail, renderApp, session, standardServer } from "./helpers";
import { libraryServer, renderGo, signedIn } from "./go-helpers";

const LOCATION = "/library/ebooks/A. Reader/The Quiet Library/A Book.epub";
const QUEUED = "Post-processing has been queued for retry.";

function management(overrides: Partial<LibraryManagement> = {}): LibraryManagement {
  return { file_location: LOCATION, attention: null, ...overrides };
}

function retryable(): LibraryManagement {
  return management({ attention: { issue: "Post-processing failed: the folder could not be written", retryable: true } });
}

function adminServer(publication: () => PublicationDetail) {
  return standardServer()
    .on("GET", /\/api\/v1\/session$/, () => ({ body: session({ admin: { url: "/sub/admin" }, capabilities: { administrator: true, can_upload: true, single_sign_on: false, hardcover_personal_access: false } }) }))
    .on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: publication() } }));
}

function writes(server: ReturnType<typeof standardServer>) {
  return server.requests.filter((request) => request.method !== "GET");
}

function detailReads(server: ReturnType<typeof standardServer>) {
  return server.requests.filter((request) => request.method === "GET" && /library\/7$/.test(request.path));
}

function files() {
  return screen.getByRole("region", { name: "Files on the server" });
}

describe("library file location and post-processing retry on the details page", () => {
  test("a member sees the files and none of the administrator's location or retry", async () => {
    const server = standardServer().on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail() } }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await screen.findByRole("table", { name: /Files stored for The Quiet Library/ });
    expect(screen.queryByRole("heading", { name: "Location on disk" })).toBeNull();
    expect(screen.queryByRole("heading", { name: "Needs attention" })).toBeNull();
    expect(screen.queryByRole("button", { name: /Retry post-processing|Remove/ })).toBeNull();
    expect(screen.queryByText(LOCATION)).toBeNull();
  });

  test("an administrator sees where the file is and the attention the classic page showed, even when the files are unavailable", async () => {
    const server = adminServer(() => detail({ availability: "unavailable", files: [], management: management({ attention: { issue: "Post-processing failed: the folder could not be written", retryable: false } }) }));
    renderApp({ server, url: "/sub/preview/library/7" });
    const region = await screen.findByRole("region", { name: "Files on the server" });
    expect(within(region).queryByRole("table")).toBeNull();
    expect(within(region).getByRole("heading", { level: 3, name: "Location on disk" })).toBeTruthy();
    expect(within(region).getByText(LOCATION).tagName).toBe("CODE");
    expect(within(region).getByRole("heading", { level: 3, name: "Needs attention" })).toBeTruthy();
    expect(within(region).getByText("Post-processing failed: the folder could not be written")).toBeTruthy();
    expect(within(region).queryByRole("button")).toBeNull();
    expect(within(region).getByText("No finished download is waiting to be processed again, so there is nothing to retry here.")).toBeTruthy();
    expect(writes(server)).toEqual([]);
  });

  test("an administrator with nothing needing attention sees the location beside the files and no retry", async () => {
    const server = adminServer(() => detail({ management: management() }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await screen.findByRole("table", { name: /Files stored for The Quiet Library/ });
    expect(within(files()).getByText(LOCATION)).toBeTruthy();
    expect(within(files()).queryByRole("heading", { name: "Needs attention" })).toBeNull();
    expect(within(files()).queryByRole("button")).toBeNull();
    expect(screen.queryByRole("button", { name: /Remove/ })).toBeNull();
  });

  test("retry sends one account-bound write, reports the server's outcome and re-reads the book", async () => {
    let current = detail({ management: retryable() });
    const server = adminServer(() => current).on("POST", /\/library\/7\/retry_post_processing$/, () => {
      current = detail({ management: management() });
      return { body: { account: ACCOUNT, retry: { outcome: "queued", message: QUEUED } } };
    });
    renderApp({ server, url: "/sub/preview/library/7", csrf: "csrf-retry" });
    await userEvent.setup().click(await screen.findByRole("button", { name: "Retry post-processing" }));
    await waitFor(() => expect(within(files()).getByRole("status").textContent).toBe(QUEUED));
    await waitFor(() => expect(screen.queryByRole("heading", { name: "Needs attention" })).toBeNull());
    expect(within(files()).getByRole("status").textContent).toBe(QUEUED);
    expect(writes(server)).toHaveLength(1);
    expect(writes(server)[0]).toMatchObject({ path: "/sub/preview/api/v1/library/7/retry_post_processing", body: {} });
    expect(writes(server)[0]?.headers["x-csrf-token"]).toBe("csrf-retry");
    expect(writes(server)[0]?.headers["x-shelfarr-account"]).toBe(ACCOUNT);
    expect(detailReads(server)).toHaveLength(2);
  });

  test("focus moves to the outcome when a successful retry takes the button away", async () => {
    let current = detail({ management: retryable() });
    const server = adminServer(() => current).on("POST", /retry_post_processing$/, () => {
      current = detail({ management: management() });
      return { body: { account: ACCOUNT, retry: { outcome: "queued", message: QUEUED } } };
    });
    renderApp({ server, url: "/sub/preview/library/7" });
    await userEvent.setup().click(await screen.findByRole("button", { name: "Retry post-processing" }));
    await waitFor(() => expect(document.activeElement).toBe(within(files()).getByRole("status")));
    expect(document.activeElement?.textContent).toBe(QUEUED);
  });

  test("a confirmed retry stays reported when the book cannot be read again afterwards", async () => {
    let reads = 0;
    const server = adminServer(() => detail({ management: retryable() }))
      .on("GET", /\/api\/v1\/library\/7$/, () => {
        reads += 1;
        return reads === 1 ? { body: { account: ACCOUNT, publication: detail({ management: retryable() }) } } : { status: 503, body: { error: "unavailable" } };
      })
      .on("POST", /retry_post_processing$/, () => ({ body: { account: ACCOUNT, retry: { outcome: "queued", message: QUEUED } } }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await userEvent.setup().click(await screen.findByRole("button", { name: "Retry post-processing" }));
    await screen.findByText("Your server had a problem", {}, { timeout: 8000 });
    expect(screen.queryByRole("heading", { level: 1, name: "The Quiet Library" })).toBeNull();
    expect(screen.getByText(QUEUED).getAttribute("role")).toBe("status");
    expect(reads).toBeGreaterThan(2);
    expect(writes(server)).toHaveLength(1);
  }, 15000);

  test("a refused retry stays explained when the book cannot be read again afterwards", async () => {
    let reads = 0;
    const server = adminServer(() => detail({ management: retryable() }))
      .on("GET", /\/api\/v1\/library\/7$/, () => {
        reads += 1;
        return reads === 1 ? { body: { account: ACCOUNT, publication: detail({ management: retryable() }) } } : { status: 503, body: { error: "unavailable" } };
      })
      .on("POST", /retry_post_processing$/, () => ({ status: 409, body: { error: "cannot_retry", message: "This book has no post-processing that can be retried now." } }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await userEvent.setup().click(await screen.findByRole("button", { name: "Retry post-processing" }));
    await screen.findByText("Your server had a problem", {}, { timeout: 8000 });
    expect(screen.queryByRole("heading", { level: 1, name: "The Quiet Library" })).toBeNull();
    expect(screen.getByText("This book has no post-processing that can be retried now.").getAttribute("role")).toBe("alert");
  }, 15000);

  test("the retry's re-read never replaces a reading status saved while it was on its way", async () => {
    let status: PublicationDetail["reading_status"] = "unread";
    let reads = 0;
    const late = deferred<{ body: unknown }>();
    const server = adminServer(() => detail({ reading_status: status, management: retryable() }))
      .on("GET", /\/api\/v1\/library\/7$/, () => {
        reads += 1;
        if (reads === 1) return { body: { account: ACCOUNT, publication: detail({ reading_status: status, management: retryable() }) } };
        const reading = { body: { account: ACCOUNT, publication: detail({ reading_status: status, management: management() }) } };
        return reads === 2 ? late.promise.then(() => reading) : reading;
      })
      .on("POST", /retry_post_processing$/, () => ({ body: { account: ACCOUNT, retry: { outcome: "queued", message: QUEUED } } }))
      .on("PUT", /\/library\/7\/reading_status$/, (request) => {
        status = (request.body as { status: PublicationDetail["reading_status"] }).status;
        return { body: { account: ACCOUNT, publication: detail({ reading_status: status, management: retryable() }) } };
      });
    renderApp({ server, url: "/sub/preview/library/7" });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("button", { name: "Retry post-processing" }));
    await waitFor(() => expect(reads).toBe(2));
    await user.selectOptions(screen.getByLabelText("Reading status"), "finished");
    await user.click(screen.getByRole("button", { name: "Save status" }));
    await screen.findByText("Saved. Your saved place is kept.");
    late.resolve({ body: null });
    await waitFor(() => expect(within(files()).getByRole("status").textContent).toBe(QUEUED));
    await waitFor(() => expect(screen.queryByRole("heading", { name: "Needs attention" })).toBeNull());
    expect((screen.getByLabelText("Reading status") as HTMLSelectElement).value).toBe("finished");
  });

  test("each outcome the server reports is shown as it said it", async () => {
    const outcomes = [
      ["recovery_pending", "The retry could not be queued now. Shelfarr kept its recovery claim and will retry by itself."],
      ["active", "Post-processing recovery is already running."],
      ["superseded", "Another post-processing recovery attempt took over this book."],
    ] as const;
    for (const [outcome, message] of outcomes) {
      const server = adminServer(() => detail({ management: retryable() })).on("POST", /retry_post_processing$/, () => ({ body: { account: ACCOUNT, retry: { outcome, message } } }));
      const { view } = renderApp({ server, url: "/sub/preview/library/7" });
      await userEvent.setup().click(await screen.findByRole("button", { name: "Retry post-processing" }));
      await waitFor(() => expect(within(files()).getByRole("status").textContent).toBe(message));
      expect(within(files()).queryByRole("alert")).toBeNull();
      view.unmount();
    }
  });

  test("a refused retry explains why and keeps the attention", async () => {
    const server = adminServer(() => detail({ management: retryable() })).on("POST", /retry_post_processing$/, () => ({
      status: 409,
      body: { error: "cannot_retry", message: "This book has no post-processing that can be retried now." },
    }));
    renderApp({ server, url: "/sub/preview/library/7" });
    await userEvent.setup().click(await screen.findByRole("button", { name: "Retry post-processing" }));
    expect((await screen.findByRole("alert")).textContent).toBe("This book has no post-processing that can be retried now.");
    expect(screen.getByRole("heading", { name: "Needs attention" })).toBeTruthy();
    expect(screen.getByRole("button", { name: "Retry post-processing" })).toBeTruthy();
    expect(within(files()).queryByRole("status")).toBeNull();
  });

  test("an account that can no longer manage the book is shown the page as it now sees it", async () => {
    let current = detail({ management: retryable() });
    const server = adminServer(() => current).on("POST", /retry_post_processing$/, () => {
      current = detail();
      return { status: 404, body: { error: "not_found" } };
    });
    renderApp({ server, url: "/sub/preview/library/7" });
    await userEvent.setup().click(await screen.findByRole("button", { name: "Retry post-processing" }));
    await waitFor(() => expect(screen.queryByText(LOCATION)).toBeNull());
    expect(screen.queryByRole("heading", { name: "Needs attention" })).toBeNull();
    expect(screen.getByRole("table", { name: /Files stored for The Quiet Library/ })).toBeTruthy();
    expect(detailReads(server)).toHaveLength(2);
    expect(writes(server)).toHaveLength(1);
  });

  test("a second click while the retry is pending sends nothing more", async () => {
    const answer = deferred<{ body: unknown }>();
    const server = adminServer(() => detail({ management: retryable() })).on("POST", /retry_post_processing$/, () => answer.promise);
    renderApp({ server, url: "/sub/preview/library/7" });
    const user = userEvent.setup();
    await user.click(await screen.findByRole("button", { name: "Retry post-processing" }));
    const pending = await screen.findByRole("button", { name: "Retrying…" });
    expect(pending.getAttribute("aria-disabled")).toBe("true");
    await user.click(pending);
    expect(writes(server)).toHaveLength(1);
    answer.resolve({ body: { account: ACCOUNT, retry: { outcome: "queued", message: QUEUED } } });
    await waitFor(() => expect(within(files()).getByRole("status").textContent).toBe(QUEUED));
    expect(writes(server)).toHaveLength(1);
  });

  test("the experimental Go server shows no management even if a publication carries it", async () => {
    const server = libraryServer(() => signedIn()).on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail({ reader_url: "/read/7", management: retryable() }) } }));
    renderGo({ server, view: "details", url: "/preview/library/7" });
    await screen.findByRole("heading", { level: 1, name: "The Quiet Library" });
    expect(screen.queryByRole("heading", { name: "Location on disk" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Retry post-processing" })).toBeNull();
  });

  test("an older or malformed management block is ignored rather than breaking the page", async () => {
    const server = adminServer(() => ({ ...detail(), management: { file_location: "" } }) as unknown as PublicationDetail);
    renderApp({ server, url: "/sub/preview/library/7" });
    await screen.findByRole("table", { name: /Files stored for The Quiet Library/ });
    expect(screen.queryByRole("heading", { name: "Location on disk" })).toBeNull();
  });
});
