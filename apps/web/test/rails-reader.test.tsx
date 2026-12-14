import { describe, expect, spyOn, test } from "bun:test";
import { createMemoryHistory } from "@tanstack/react-router";
import { render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { App } from "../src/App";
import { resetFirstPage } from "../src/components/PageHeading";
import { readerEnvelopeSchema, type Boot, type GoBoot, type PublicationDetail } from "../src/contract";
import { GoApp } from "../src/go/GoApp";
import { RailsOffline } from "../src/offline/RailsOffline";
import { publicationReaderHref, summaryReaderHref } from "../src/reader/links";
import { createAppRouter } from "../src/router";
import { createServices } from "../src/services";
import { signedIn, signedOut } from "./go-helpers";
import { ACCOUNT, FakeServer, MOUNT, boot, detail, page, session, summary } from "./helpers";
import { EPUB_ID, MemoryOfflineStore, savedBook } from "./offline-helpers";

const API = `${MOUNT}/api/v1`;
const OFFLINE = { worker: `${MOUNT}/read/offline-worker.js`, scope: `${MOUNT}/read/`, downloads: `${MOUNT}/read/downloads` };
const FORMATS = ["cbz", "epub", "pdf"];
const railsBoot: Boot = { ...boot, reader_formats: FORMATS, offline: OFFLINE };

function readerBoot(view: GoBoot["view"]): GoBoot {
  return { version: 1, runtime: "rails", view, mount: MOUNT, api: API, reader_formats: FORMATS, offline: OFFLINE, classic_downloads: "/sub/read/downloads", reader_engine: "/sub/assets/consumer_reader_engine-0123abcd.js" };
}

const track = { id: "a".repeat(64), filename: "Part 1.mp3", format: "mp3", media_type: "audio/mpeg", size_bytes: 10, position: 0, url: `${API}/accounts/${ACCOUNT}/library/8/assets/${"a".repeat(64)}` };

function readerServer(bootstrap: () => unknown, publication: object) {
  return new FakeServer()
    .on("GET", /\/auth\/bootstrap$/, () => ({ body: bootstrap() }))
    .on("GET", /\/api\/v1\/session$/, () => ({ body: session() }))
    .on("GET", /\/api\/v1\/library\/8\/reader$/, () => ({ body: { account: ACCOUNT, publication } }));
}

function renderReader(server: FakeServer, view: GoBoot["view"] = "reader", url = `${MOUNT}/read/8`, store = new MemoryOfflineStore()) {
  resetFirstPage();
  window.history.replaceState(null, "", url);
  return render(<GoApp boot={readerBoot(view)} fetcher={server.fetcher} store={store} />);
}

function renderRails(server: FakeServer, url: string, store = new MemoryOfflineStore(), appBoot: Boot = railsBoot) {
  resetFirstPage();
  const services = createServices({ boot: appBoot, csrfToken: () => "meta-token", fetcher: server.fetcher });
  const router = createAppRouter({ basepath: MOUNT, history: createMemoryHistory({ initialEntries: [url] }) });
  return render(
    <RailsOffline services={services} store={store} fetcher={server.fetcher}>
      <App services={services} router={router} />
    </RailsOffline>,
  );
}

function withWorker(): () => void {
  const targets: [object, string][] = [[window, "isSecureContext"], [globalThis, "isSecureContext"], [navigator, "serviceWorker"], [globalThis, "caches"], [globalThis, "indexedDB"]];
  const saved = targets.map(([target, key]) => Object.getOwnPropertyDescriptor(target, key));
  const registration = { scope: new URL(OFFLINE.scope, window.location.href).href, active: { scriptURL: new URL(OFFLINE.worker, window.location.href).href }, unregister: async () => true };
  const values = [true, true, { getRegistration: async () => registration, register: async () => registration }, { keys: async () => [] }, {}];
  targets.forEach(([target, key], index) => Object.defineProperty(target, key, { value: values[index], configurable: true }));
  return () =>
    targets.forEach(([target, key], index) => {
      const previous = saved[index];
      if (previous) Object.defineProperty(target, key, previous);
      else Reflect.deleteProperty(target, key);
    });
}

describe("the reader served by Rails", () => {
  test("opens the player from the Rails session and says audiobooks can't be saved here", async () => {
    const publication = { id: "8", title: "Spoken Sampler", author: null, book_type: "audiobook", content_kind: "book", reading_status: "unread", assets: [track], other_formats: [], progress: null, classic_reader: { url: "/sub/read/8", read_along: false } };
    const server = readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), publication);
    renderReader(server);
    await screen.findByRole("heading", { level: 1, name: "Spoken Sampler" });
    expect(screen.queryByText("Choose a file")).toBeNull();
    expect(screen.getByRole("link", { name: "Back to the book" }).getAttribute("href")).toBe(`${MOUNT}/library/8`);
    expect(screen.getByText("This book can't be saved here yet: this reader keeps EPUBs offline, not audiobooks.")).toBeTruthy();
    expect(screen.queryByRole("link", { name: "Download it in the web reader" })).toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Offline copy" }));
    expect(screen.getByRole("link", { name: "Download it in the web reader" }).getAttribute("href")).toBe("/sub/read/8");
    expect(server.called("GET", /\/library\/8\/reader$/)[0]?.headers["x-shelfarr-account"]).toBe(ACCOUNT);
    expect(server.called("PUT", /progress$/)).toEqual([]);
  });

  test("the shared reader keeps an autosaving reading status beside the book's title, and says when a save fails", async () => {
    const publication = { id: "8", title: "Spoken Sampler", author: null, book_type: "audiobook", content_kind: "book", reading_status: "in_progress", assets: [track], other_formats: [], progress: null };
    let answer: () => unknown = () => ({ body: { account: ACCOUNT, publication: detail({ id: "8", title: "Spoken Sampler", reading_status: "finished" }) } });
    const server = readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), publication).on("PUT", /\/api\/v1\/library\/8\/reading_status$/, () => answer() as never);
    renderReader(server);
    await screen.findByRole("heading", { level: 1, name: "Spoken Sampler" });
    const bar = screen.getByRole("banner");
    expect([within(bar).getByText("Listening").className, within(bar).getByText("Spoken Sampler").className]).toEqual(["reader-kind", "reader-bar-book"]);
    const field = within(bar).getByLabelText("Reading status") as HTMLSelectElement;
    expect(field.value).toBe("in_progress");
    await userEvent.selectOptions(field, "finished");
    expect(await screen.findByText("Reading status saved. Your saved place is kept.")).toBeTruthy();
    expect(server.called("PUT", /reading_status$/).map((request) => [request.body, request.headers["x-shelfarr-account"]])).toEqual([[{ status: "finished" }, ACCOUNT]]);
    answer = () => ({ status: 422, body: { error: "invalid_reading_status", message: "That status can't be used." } });
    await userEvent.selectOptions(field, "unread");
    expect((await within(bar).findByRole("alert")).textContent).toContain("The status wasn't saved. Reload the page and try again.");
    answer = () => Promise.reject(new TypeError("Failed to fetch"));
    await userEvent.click(within(bar).getByRole("button", { name: "Try again" }));
    await waitFor(() => expect(within(bar).getByRole("alert").textContent).toContain("The status wasn't saved. Check your connection, then try again."));
  });

  test("leaving the shared reader waits for the reading status chosen last", async () => {
    const publication = { id: "8", title: "Spoken Sampler", author: null, book_type: "audiobook", content_kind: "book", reading_status: "in_progress", assets: [track], other_formats: [], progress: null };
    const answers: (() => void)[] = [];
    const server = readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), publication).on(
      "PUT",
      /\/api\/v1\/library\/8\/reading_status$/,
      (request) =>
        new Promise((release) => answers.push(() => release({ body: { account: ACCOUNT, publication: detail({ id: "8", reading_status: (request.body as { status: PublicationDetail["reading_status"] }).status }) } }))) as never,
    );
    const left: string[] = [];
    const assign = spyOn(window.location, "assign").mockImplementation((href: string | URL) => void left.push(String(href)));
    const back = spyOn(window.history, "back").mockImplementation(() => void left.push("back"));
    try {
      renderReader(server);
      await screen.findByRole("heading", { level: 1, name: "Spoken Sampler" });
      const field = within(screen.getByRole("banner")).getByLabelText("Reading status");
      await userEvent.selectOptions(field, "finished");
      await userEvent.selectOptions(field, "unread");
      await waitFor(() => expect(answers).toHaveLength(1));
      const unload = new Event("beforeunload", { cancelable: true });
      window.dispatchEvent(unload);
      expect(unload.defaultPrevented).toBe(true);
      await userEvent.click(screen.getByRole("link", { name: /^Back/ }));
      await new Promise((resolve) => setTimeout(resolve, 20));
      expect(left).toEqual([]);
      answers[0]!();
      await waitFor(() => expect(answers).toHaveLength(2));
      expect(left).toEqual([]);
      answers[1]!();
      await waitFor(() => expect(left).toHaveLength(1));
      expect(server.called("PUT", /reading_status$/).map((request) => request.body)).toEqual([{ status: "finished" }, { status: "unread" }]);
      const settled = new Event("beforeunload", { cancelable: true });
      window.dispatchEvent(settled);
      expect(settled.defaultPrevented).toBe(false);
    } finally {
      assign.mockRestore();
      back.mockRestore();
    }
  });

  test("a book with no file to open offers no offline copy", async () => {
    const publication = { id: "8", title: "Empty Shelf", author: null, book_type: "ebook", content_kind: "book", reading_status: "unread", assets: [], other_formats: [], progress: null, classic_reader: { url: "/sub/read/8", read_along: false } };
    renderReader(readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), publication));
    await screen.findByRole("heading", { level: 1, name: "Empty Shelf" });
    expect(screen.queryByRole("button", { name: "Offline copy" })).toBeNull();
    expect(screen.queryByText(/can't be saved here yet/)).toBeNull();
  });

  test("a book with several files lets the reader choose another without changing the saved place", async () => {
    const first = { id: "c".repeat(64), filename: "First.pdf", format: "pdf", media_type: "application/pdf", size_bytes: 10, position: 0, url: `${API}/accounts/${ACCOUNT}/library/8/assets/${"c".repeat(64)}` };
    const second = { ...first, id: "d".repeat(64), filename: "Second.pdf", position: 1, url: `${API}/accounts/${ACCOUNT}/library/8/assets/${"d".repeat(64)}` };
    const progress = { asset_id: second.id, locator: { href: "document.pdf", type: null, locations: { position: 1 } }, position_seconds: null, version: 2, observed_at: null, updated_at: "2026-11-22T10:00:00.000Z", client_mutation_id: "m" };
    const publication = { id: "8", title: "Two Files", author: null, book_type: "ebook", content_kind: "book", reading_status: "in_progress", assets: [first, second], other_formats: [], progress, classic_reader: { url: "/sub/read/8", read_along: false } };
    expect(readerEnvelopeSchema.safeParse({ account: ACCOUNT, publication }).success).toBe(true);
    const server = readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), publication);
    renderReader(server);
    const picker = (await screen.findByText("Choose a file")).closest("details") as HTMLDetailsElement;
    picker.open = true;
    expect(within(picker).getByText("Second.pdf").getAttribute("aria-current")).toBe("true");
    expect(within(picker).getByRole("link", { name: "First.pdf" }).getAttribute("href")).toBe(`${MOUNT}/read/8?asset=${first.id}`);
    expect(server.called("PUT", /progress$/)).toEqual([]);
  });

  test("a refusal from the reader API checks the session, and an account the server no longer serves loses offline access", async () => {
    let refused = false;
    const server = new FakeServer()
      .on("GET", /\/auth\/bootstrap$/, () => ({ body: { ...signedIn(), offline_expires_in: 3600 } }))
      .on("GET", /\/api\/v1\/session$/, () => (refused ? { status: 404, body: { error: "not_found" } } : { body: session() }))
      .on("GET", /\/api\/v1\/library\/8\/reader$/, () => {
        refused = true;
        return { status: 404, body: { error: "not_found" } };
      });
    const store = new MemoryOfflineStore();
    store.record = { account: ACCOUNT, confirmedAt: Date.now() - 1000, validForMs: 3_600_000 };
    renderReader(server, "reader", `${MOUNT}/read/8`, store);
    await screen.findByRole("heading", { name: "The signed-in account changed" });
    expect(server.called("GET", /\/api\/v1\/session$/).length).toBeGreaterThan(0);
    await waitFor(() => expect(store.record).toBeNull());
  });

  test("a book without read-along shows no narration offer", async () => {
    const publication = { id: "8", title: "Plain Sampler", author: null, book_type: "audiobook", content_kind: "book", reading_status: "unread", assets: [track], other_formats: [], progress: null, classic_reader: { url: "/sub/read/8", read_along: false } };
    renderReader(readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), publication));
    await screen.findByRole("heading", { level: 1, name: "Plain Sampler" });
    expect(screen.queryByRole("link", { name: "Open with read-along" })).toBeNull();
  });

  test("an EPUB whose narration this reader plays stays here instead of offering the classic reader, and other read-along states explain themselves", async () => {
    const epubId = "e".repeat(64);
    const manifestUrl = `${API}/accounts/${ACCOUNT}/library/8/assets/${epubId}/read_along`;
    const narrated = { status: "available", source: "media_overlay", generation: "c".repeat(64), manifest_url: manifestUrl, coverage: { complete: true, text_sections: 2, aligned_sections: 2, cues: 8, audio_ms: 14400 }, text_bytes: 4096, audio_bytes: 90000 };
    const epub = (read_along?: object) => ({ id: epubId, filename: "Garden.epub", format: "epub", media_type: "application/epub+zip", size_bytes: 90000, position: 0, url: `${API}/accounts/${ACCOUNT}/library/8/assets/${epubId}`, ...(read_along ? { read_along } : {}) });
    const book = (asset: object) => ({ id: "8", title: "The Narrated Garden", author: null, book_type: "ebook", content_kind: "book", reading_status: "unread", assets: [asset], other_formats: [], progress: null, classic_reader: { url: "/sub/read/8", read_along: true } });

    expect(readerEnvelopeSchema.parse({ account: ACCOUNT, publication: { ...book(epub(narrated)), read_along_audiobook: { id: "9", title: "Spoken", progress: null } } }).publication.assets[0]?.read_along?.manifest_url).toBe(manifestUrl);

    const network = globalThis.fetch;
    const fetched: [string, RequestInit | undefined][] = [];
    globalThis.fetch = (async (input: RequestInfo | URL, init?: RequestInit) => {
      fetched.push([String(input), init]);
      return new Response(JSON.stringify({ error: "not_found" }), { status: 404, headers: { "Content-Type": "application/json" } });
    }) as typeof fetch;
    try {
      const first = renderReader(readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), book(epub(narrated))));
      await screen.findByRole("heading", { level: 1, name: "The Narrated Garden" });
      expect(screen.queryByRole("link", { name: "Open with read-along" })).toBeNull();
      await waitFor(() => expect(fetched.map(([path]) => path)).toContain(manifestUrl));
      expect(fetched.find(([path]) => path === manifestUrl)?.[1]).toMatchObject({ credentials: "same-origin", redirect: "error", cache: "no-store" });
      first.unmount();

      const alternate = { ...epub(narrated), id: "f".repeat(64), filename: "Narrated Garden.epub", position: 1 };
      const second = renderReader(readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), { ...book(epub()), assets: [epub(), alternate] }));
      const picker = (await screen.findByText("Choose a file")).closest("details") as HTMLDetailsElement;
      picker.open = true;
      expect(within(picker).getByRole("link", { name: "Narrated Garden.epub · Read-along" }).getAttribute("href")).toBe(`${MOUNT}/read/8?asset=${alternate.id}`);
      second.unmount();

      renderReader(readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), book(epub({ status: "stale", source: "imported", reason: "The audiobook's files changed since the alignment was imported." }))));
      await screen.findByText("The audiobook's files changed since the alignment was imported. Reading works as usual.");
      expect(screen.queryByText("Choose a file")).toBeNull();
    } finally {
      globalThis.fetch = network;
    }
  });

  test("a session that ended sends the reader to Rails' own sign-in instead of a password form", async () => {
    const server = readerServer(() => ({ ...signedOut(), sign_in: { available: false, reason: "rails_sign_in" } }), {});
    renderReader(server);
    const link = await screen.findByRole("link", { name: "Sign in to Shelfarr" });
    expect(link.getAttribute("href")).toBe(window.location.href);
    expect(screen.queryByLabelText("Username")).toBeNull();
    expect(server.called("POST", /\/auth\/login$/)).toEqual([]);
  });

  test("Downloads points to the downloads kept by the web reader without touching them", async () => {
    const store = new MemoryOfflineStore();
    store.record = { account: ACCOUNT, confirmedAt: Date.now(), validForMs: 3_600_000 };
    renderReader(readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), {}), "downloads", `${MOUNT}/read/downloads`, store);
    const section = (await screen.findByRole("heading", { name: "Saved in the web reader" })).closest("section") as HTMLElement;
    expect(within(section).getByRole("link", { name: "Open those downloads" }).getAttribute("href")).toBe("/sub/read/downloads");
  });

  test("offline, Downloads still points to the web reader's own downloads", async () => {
    const store = new MemoryOfflineStore();
    store.record = { account: ACCOUNT, confirmedAt: Date.now(), validForMs: 3_600_000 };
    const unreachable = new FakeServer().on("GET", /\/auth\/bootstrap$/, () => {
      throw new TypeError("Failed to fetch");
    });
    renderReader(unreachable, "downloads", `${MOUNT}/read/downloads`, store);
    await screen.findByText(/You're offline\./);
    const section = screen.getByRole("heading", { name: "Saved in the web reader" }).closest("section") as HTMLElement;
    expect(within(section).getByRole("link", { name: "Open those downloads" }).getAttribute("href")).toBe("/sub/read/downloads");
  });
});

describe("the Go runtime keeps its offline controls", () => {
  test("an audiobook's Go player and details offer no Rails download fallback", async () => {
    const publication = { id: "8", title: "Go Sampler", author: null, book_type: "audiobook", content_kind: "book", reading_status: "unread", assets: [track], other_formats: [], progress: null };
    const server = readerServer(() => ({ ...signedIn(), offline_expires_in: 3600 }), publication);
    resetFirstPage();
    window.history.replaceState(null, "", "/preview/library/8/read");
    render(<GoApp boot={{ version: 1, runtime: "go", view: "reader", mount: "/preview", api: "/preview/api/v1", offline: { worker: "/preview/offline-worker.js", scope: "/preview/library/", downloads: "/preview/library/downloads" }, reader_engine: "/preview/assets/reader-engine.0123456789abcdef.js" }} fetcher={server.fetcher} store={new MemoryOfflineStore()} />);
    await screen.findByRole("heading", { level: 1, name: "Go Sampler" });
    expect(screen.queryByText(/can't be saved here yet/)).toBeNull();
    expect(screen.queryByRole("button", { name: "Offline copy" })).toBeNull();
    expect(screen.queryByRole("link", { name: "Download it in the web reader" })).toBeNull();
  });
});

describe("the Go runtime's book details", () => {
  test("an audiobook's details offer neither the player's download nor a Rails fallback", async () => {
    const audiobook = detail({ id: "8", title: "Go Spoken", action: "listen", book_type: "audiobook", format_label: "Audiobook", reader_url: "/preview/library/8/read", files: [{ ...detail().files[0]!, format: "mp3" }] });
    const server = new FakeServer()
      .on("GET", /\/auth\/bootstrap$/, () => ({ body: { ...signedIn(), offline_expires_in: 3600 } }))
      .on("GET", /\/api\/v1\/session$/, () => ({ body: session() }))
      .on("GET", /\/api\/v1\/library\/8$/, () => ({ body: { account: ACCOUNT, publication: audiobook } }));
    resetFirstPage();
    window.history.replaceState(null, "", "/preview/library/8");
    render(<GoApp boot={{ version: 1, runtime: "go", view: "details", mount: "/preview", api: "/preview/api/v1", offline: { worker: "/preview/offline-worker.js", scope: "/preview/library/", downloads: "/preview/library/downloads" } }} fetcher={server.fetcher} store={new MemoryOfflineStore()} />);
    await screen.findByRole("heading", { level: 1, name: "Go Spoken" });
    await new Promise((resolve) => setTimeout(resolve, 30));
    expect(screen.queryByRole("heading", { name: "Offline listening" })).toBeNull();
    expect(screen.queryByText(/can't be saved here yet/)).toBeNull();
    expect(screen.queryByRole("link", { name: /^Download (it in the web reader|in the player)$/ })).toBeNull();
  });
});

describe("reader links in the Rails library", () => {
  const services = (formats: readonly string[] | undefined) => ({ mode: "rails" as const, boot: { mount: MOUNT, ...(formats ? { reader_formats: formats } : {}) } });

  test("open the TypeScript reader for every format the server's reader opens, and keep the web reader address otherwise", () => {
    const epub = detail();
    const comic: PublicationDetail = detail({ format_label: "Comic", content_kind: "graphic", files: [{ ...detail().files[0]!, format: "cbz" }] });
    const audio = summary({ id: "8", action: "listen", book_type: "audiobook", format_label: "Audiobook", reader_url: "/sub/read/8" });
    expect(publicationReaderHref(epub, services(FORMATS))).toBe(`${MOUNT}/read/7`);
    expect(publicationReaderHref(comic, services(FORMATS))).toBe(`${MOUNT}/read/7`);
    expect(summaryReaderHref(audio, services(FORMATS))).toBe(`${MOUNT}/read/8`);
    expect(summaryReaderHref(summary({ format_label: "Mystery" }), services(FORMATS))).toBe("/sub/read/7");
    expect(publicationReaderHref(epub, services(undefined))).toBe("/sub/read/7");
    expect(summaryReaderHref(audio, services(undefined))).toBe("/sub/read/8");
    expect(publicationReaderHref(detail({ availability: "unavailable", files: [] }), services(FORMATS))).toBe("/sub/read/7");
  });
});

describe("offline copies from the Rails library", () => {
  function libraryServer(bootstrap: () => unknown) {
    return new FakeServer()
      .on("GET", /\/auth\/bootstrap$/, () => ({ body: bootstrap() }))
      .on("GET", /\/api\/v1\/session$/, () => ({ body: session() }))
      .on("GET", /\/api\/v1\/continue/, () => ({ body: { account: ACCOUNT, items: [] } }))
      .on("GET", /\/api\/v1\/library(\?|$)/, () => ({ body: page([summary()]) }))
      .on("GET", /\/api\/v1\/library\/7$/, () => ({ body: { account: ACCOUNT, publication: detail() } }))
      .on("GET", /\/api\/v1\/library\/9$/, () => ({ body: { account: ACCOUNT, publication: detail({ id: "9", format_label: "PDF", reader_url: "/sub/read/9", files: [{ ...detail().files[0]!, format: "pdf" }] }) } }))
      .on("PUT", /\/api\/v1\/library\/7\/progress$/, (request) => ({
        body: { account: ACCOUNT, progress: { ...(request.body as object), position_seconds: null, version: 1, updated_at: "2026-11-22T12:00:00.000Z" } },
      }));
  }

  test("an EPUB's details open the TypeScript reader and offer saving once Rails confirms the account", async () => {
    renderRails(libraryServer(() => ({ ...signedIn(), offline_expires_in: 3600 })), `${MOUNT}/library/7`);
    const section = (await screen.findByRole("heading", { name: "Offline reading" })).closest("section") as HTMLElement;
    expect(within(section).getByRole("button", { name: "Save for offline reading" })).toBeTruthy();
    expect(screen.getByRole("link", { name: /Start reading/ }).getAttribute("href")).toBe(`${MOUNT}/read/7`);
  });

  test("a PDF's details say it can't be saved here and point to the reader that downloads it", async () => {
    renderRails(libraryServer(() => ({ ...signedIn(), offline_expires_in: 3600 })), `${MOUNT}/library/9`);
    expect(await screen.findByText("This book can't be saved here yet: this reader keeps EPUBs offline, not PDFs.")).toBeTruthy();
    expect(screen.getByRole("link", { name: "Download it in the web reader" }).getAttribute("href")).toBe("/sub/read/9");
    expect(screen.getByRole("link", { name: /Start reading/ }).getAttribute("href")).toBe(`${MOUNT}/read/9`);
  });

  test("an audiobook's details point to the player's download instead of saying audiobooks can't be saved", async () => {
    const audiobook = detail({ id: "8", title: "Spoken", action: "listen", book_type: "audiobook", format_label: "Audiobook", reader_url: "/sub/read/8", files: [{ ...detail().files[0]!, format: "mp3" }] });
    const server = libraryServer(() => ({ ...signedIn(), offline_expires_in: 3600 })).on("GET", /\/api\/v1\/library\/8$/, () => ({ body: { account: ACCOUNT, publication: audiobook } }));
    const restore = withWorker();
    try {
      renderRails(server, `${MOUNT}/library/8`);
      const section = (await screen.findByRole("heading", { name: "Offline listening" })).closest("section") as HTMLElement;
      expect(within(section).getByText(/choose Download to keep this audiobook on this device/)).toBeTruthy();
      expect(within(section).getByRole("link", { name: "Download in the player" }).getAttribute("href")).toBe("/sub/read/8");
      expect(screen.queryByText(/can't be saved here yet/)).toBeNull();
      expect(screen.queryByRole("heading", { name: "Offline reading" })).toBeNull();
    } finally {
      restore();
    }
  });

  test("an audiobook whose files are unavailable offers nothing to download", async () => {
    const audiobook = detail({ id: "8", title: "Spoken", action: "listen", book_type: "audiobook", format_label: "Audiobook", availability: "unavailable", reader_url: "/sub/read/8", files: [] });
    const server = libraryServer(() => ({ ...signedIn(), offline_expires_in: 3600 })).on("GET", /\/api\/v1\/library\/8$/, () => ({ body: { account: ACCOUNT, publication: audiobook } }));
    renderRails(server, `${MOUNT}/library/8`);
    expect(await screen.findByText(/The files for this book are not available on the server right now/)).toBeTruthy();
    await new Promise((resolve) => setTimeout(resolve, 30));
    expect(screen.queryByRole("heading", { name: "Offline listening" })).toBeNull();
    expect(screen.queryByRole("link", { name: /^Download (it in the web reader|in the player)$/ })).toBeNull();
  });

  test("nothing offline is offered when the bootstrap names another account or nobody", async () => {
    for (const answer of [{ ...signedIn("4"), offline_expires_in: 3600 }, signedOut()]) {
      const view = renderRails(libraryServer(() => answer), `${MOUNT}/library/7`);
      await screen.findByRole("heading", { name: detail().title });
      await new Promise((resolve) => setTimeout(resolve, 30));
      expect(screen.queryByRole("heading", { name: "Offline reading" })).toBeNull();
      view.unmount();
    }
  });

  test("a place reached offline is sent when the Rails library opens, with the bootstrap's token and its own activity time", async () => {
    const observedAt = "2026-11-20T11:00:00.000Z";
    const locator = { href: "OEBPS/two.xhtml", type: "application/xhtml+xml", locations: { progression: 0.5, totalProgression: 0.75 } };
    const store = new MemoryOfflineStore();
    store.record = { account: ACCOUNT, confirmedAt: Date.now(), validForMs: 3_600_000 };
    store.saved.set(`${ACCOUNT}|7`, savedBook({ key: `${ACCOUNT}|7`, account: ACCOUNT, devicePlace: { asset_id: EPUB_ID, locator, observedAt, recordedAt: Date.now() - 1000, upload: { state: "pending", request: null, rebases: 0 } } }));
    const server = libraryServer(() => ({ ...signedIn(ACCOUNT, "rails-form-token"), offline_expires_in: 3600 }));
    const restore = withWorker();
    try {
      renderRails(server, `${MOUNT}/library`, store);
      await waitFor(() => expect(server.called("PUT", /progress$/)).toHaveLength(1));
      const sent = server.called("PUT", /progress$/)[0]!;
      expect(sent.path).toBe(`${API}/library/7/progress`);
      expect(sent.body).toEqual({ asset_id: EPUB_ID, locator, observed_at: observedAt, expected_version: 0, client_mutation_id: expect.any(String) });
      expect([sent.headers["x-csrf-token"], sent.headers["x-shelfarr-account"]]).toEqual(["rails-form-token", ACCOUNT]);
      await waitFor(() => expect(store.saved.get(`${ACCOUNT}|7`)?.devicePlace?.upload).toEqual({ state: "synced", version: 1 }));
    } finally {
      restore();
    }
  });

  test("Keep going in the Rails library resumes in the shared reader and player", async () => {
    const items = [
      summary({ id: "7", progress_label: "12% read", reading_status: "in_progress" }),
      summary({ id: "8", title: "Spoken", action: "listen", book_type: "audiobook", format_label: "Audiobook", progress_label: "Resume at 0:17", reading_status: "in_progress", reader_url: "/sub/read/8" }),
    ];
    const server = libraryServer(() => ({ ...signedIn(), offline_expires_in: 3600 })).on("GET", /\/api\/v1\/continue/, () => ({ body: { account: ACCOUNT, items } }));
    renderRails(server, `${MOUNT}/library`);
    const shelf = await screen.findByRole("region", { name: "Keep going" });
    await waitFor(() => expect([...shelf.querySelectorAll("a.resume-link")].map((link) => link.getAttribute("href"))).toEqual([`${MOUNT}/read/7`, `${MOUNT}/read/8`]));
  });

  test("a Rails library without the reader keeps the web reader links and asks nothing about offline", async () => {
    const server = libraryServer(() => ({ ...signedIn(), offline_expires_in: 3600 }));
    renderRails(server, `${MOUNT}/library/7`, new MemoryOfflineStore(), boot);
    expect((await screen.findByRole("link", { name: /Start reading/ })).getAttribute("href")).toBe("/sub/read/7");
    await new Promise((resolve) => setTimeout(resolve, 30));
    expect(server.called("GET", /\/auth\/bootstrap$/)).toEqual([]);
    expect(screen.queryByRole("heading", { name: "Offline reading" })).toBeNull();
  });
});
