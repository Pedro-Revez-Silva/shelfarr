import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, spyOn, test } from "bun:test";
import { render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { ConsumerProgressSync, downloads } from "../src/read/classic";
import { ReadApp } from "../src/read/ReadApp";
import { ACCOUNT, BASE, COOKIE, DEPLOYMENT, TRACK, accountAnswer, audiobook, installClassicEnvironment, json, readBoot, routedFetch, setCookie, type Environment, type Route } from "./read-helpers";

const realFetch = globalThis.fetch;
let environment: Environment;
const AUDIO = new Uint8Array([1, 2, 3, 4, 5, 6]);
const KEY = downloads.recordKey(downloads.scopeOf(DEPLOYMENT, ACCOUNT), "8");
const MEDIA = `shelfarr-offline-media.v1|${DEPLOYMENT}|${ACCOUNT}`;

beforeAll(() => {
  environment = installClassicEnvironment();
});
afterAll(() => {
  globalThis.fetch = realFetch;
  environment.restore();
});
beforeEach(() => setCookie(COOKIE, "marker-1"));
afterEach(() => {
  globalThis.fetch = routedFetch([]);
  window.localStorage.clear();
  setCookie(COOKIE, null);
  document.head.innerHTML = "";
});

const account: Route = (request) => (new URL(request.url).pathname === readBoot.account ? json(accountAnswer()) : null);
const publications: Route = (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [audiobook()] }) : null);
const media: Route = (request) =>
  new URL(request.url).pathname === `${BASE}/read/8/assets/${TRACK}` ? new Response(AUDIO, { headers: { "Content-Type": "audio/mpeg", "Content-Length": "6", ETag: `"${TRACK}"` } }) : null;

function open(path: string) {
  window.history.replaceState(null, "", path);
  document.head.innerHTML = '<meta name="csrf-token" content="">';
  return render(<ReadApp boot={readBoot} />);
}

describe("/read online", () => {
  test("opens the reader from the server, confirms the account and keeps the audiobook offline", async () => {
    globalThis.fetch = routedFetch([account, publications, media]);
    open(`${BASE}/read/8`);
    expect(await screen.findByRole("heading", { name: "A Listening Life" })).toBeTruthy();
    expect(document.querySelector<HTMLMetaElement>('meta[name="csrf-token"]')?.content).toBe("fresh-token");
    await screen.findByText("Listen without a connection · 6 bytes");
    const control = screen.getByRole("region", { name: "Offline reading" });
    setCookie(COOKIE, "marker-1");
    await userEvent.click(within(control).getByRole("button", { name: "Download" }));
    await within(control).findByText(/Available offline · 6 bytes/, {}, { timeout: 4000 });
    expect(within(control).queryByRole("link", { name: "Manage downloads" })).toBeNull();
    await userEvent.click(within(control).getByRole("button", { name: "Download options" }));
    expect(within(control).getByRole("button", { name: "Download options" }).getAttribute("aria-expanded")).toBe("true");
    expect(within(control).getByRole("link", { name: "Manage downloads" }).getAttribute("href")).toBe(`${BASE}/read/downloads`);
    expect(within(control).getByRole("button", { name: "Remove" })).toBeTruthy();
    const record = await downloads.getRecord(KEY);
    expect(record?.publication?.assets.map((asset) => asset.id)).toEqual([TRACK]);
    expect(environment.caches.stores.get(MEDIA)?.entries.has(`http://shelf.test${BASE}/read/8/assets/${TRACK}`)).toBe(true);
    expect((await downloads.activeAccount(BASE))?.account).toBe(ACCOUNT);
  });

  test("the download pill is marked only while the kept copy matches the book; a newer edition asks for an update", async () => {
    globalThis.fetch = routedFetch([account, publications, media]);
    const first = open(`${BASE}/read/8`);
    const region = () => screen.getByRole("region", { name: "Offline reading" });
    await waitFor(() => expect(["none", "ready"]).toContain(region().getAttribute("data-offline-state") ?? ""), { timeout: 4000 });
    if (region().getAttribute("data-offline-state") === "none") await userEvent.click(within(region()).getByRole("button", { name: "Download" }));
    await waitFor(() => expect(region().getAttribute("data-offline-state")).toBe("ready"), { timeout: 4000 });
    const mark = (trigger: HTMLElement) => trigger.querySelector("svg path")?.getAttribute("d");
    expect(within(region()).getByRole("button", { name: "Download options" }).classList.contains("reader-pill--active")).toBe(true);
    expect(mark(within(region()).getByRole("button", { name: "Download options" }))).toBe("M5 12.5l4.5 4.5L19 7.5");
    first.unmount();
    const NEWER = "c".repeat(64);
    const newer = audiobook({ assets: [{ id: NEWER, filename: "Part 1.mp3", format: "mp3", media_type: "audio/mpeg", size_bytes: 7, position: 0, content_url: `${BASE}/read/8/assets/${NEWER}` }] });
    globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [newer] }) : null), media]);
    open(`${BASE}/read/8`);
    await waitFor(() => expect(region().getAttribute("data-offline-state")).toBe("update"), { timeout: 4000 });
    const trigger = within(region()).getByRole("button", { name: "Download options" });
    expect(trigger.textContent).toContain("Update");
    expect(trigger.classList.contains("reader-pill--active")).toBe(false);
    expect(mark(trigger)).toBe("M12 4v11");
  });

  test("a download that couldn't start says why, and the note can be dismissed", async () => {
    const saved = Object.getOwnPropertyDescriptor(navigator, "storage");
    Object.defineProperty(navigator, "storage", { configurable: true, value: { estimate: async () => ({ quota: 10, usage: 10 }), persisted: async () => false, persist: async () => false } });
    try {
      const book = audiobook({ id: "11", progress_url: `${BASE}/read/11/progress`, assets: [{ id: TRACK, filename: "Part 1.mp3", format: "mp3", media_type: "audio/mpeg", size_bytes: 6, position: 0, content_url: `${BASE}/read/11/assets/${TRACK}` }] });
      globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [book] }) : null)]);
      open(`${BASE}/read/11`);
      const region = () => screen.getByRole("region", { name: "Offline reading" });
      await waitFor(() => expect(region().getAttribute("data-offline-state")).toBe("none"), { timeout: 4000 });
      await userEvent.click(within(region()).getByRole("button", { name: "Download" }));
      const note = await within(region()).findByRole("alert", {}, { timeout: 4000 });
      expect(note.querySelector("p")?.textContent?.length ?? 0).toBeGreaterThan(0);
      const message = note.querySelector("p")?.textContent;
      await userEvent.click(within(note).getByRole("button", { name: "Dismiss" }));
      expect(within(region()).queryByRole("alert")).toBeNull();
      expect(region().getAttribute("data-offline-state")).toBe("none");
      await userEvent.click(within(region()).getByRole("button", { name: "Download" }));
      expect((await within(region()).findByRole("alert", {}, { timeout: 4000 })).querySelector("p")?.textContent).toBe(message);
    } finally {
      if (saved) Object.defineProperty(navigator, "storage", saved);
      else Reflect.deleteProperty(navigator, "storage");
    }
  });

  test("a book the server can't keep offline says so instead of offering a download", async () => {
    const book = audiobook({ id: "12", offline: undefined, progress_url: `${BASE}/read/12/progress` });
    globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [book] }) : null)]);
    open(`${BASE}/read/12`);
    const region = await screen.findByRole("region", { name: "Offline reading" }, { timeout: 4000 });
    await waitFor(() => expect(region.getAttribute("data-offline-state")).toBe("unavailable"));
    expect(within(region).getByText("This book can't be kept offline in the web reader.")).toBeTruthy();
    expect(within(region).queryByRole("button", { name: "Download" })).toBeNull();
  });

  test("a book with several files offers a choice of file, but an audiobook's tracks don't", async () => {
    const file = (id: string, filename: string, position: number) => ({ id, filename, format: "mobi", media_type: "application/x-mobipocket-ebook", size_bytes: 6, position, content_url: `${BASE}/read/13/assets/${id}` });
    const ebook = audiobook({ id: "13", book_type: "ebook", progress_url: `${BASE}/read/13/progress`, assets: [file("d".repeat(64), "Book.mobi", 0), file("e".repeat(64), "Book (alt).mobi", 1)] });
    const tracks = audiobook({ id: "14", progress_url: `${BASE}/read/14/progress`, assets: [0, 1].map((position) => ({ id: String(position + 5).repeat(64), filename: `Part ${position + 1}.mp3`, format: "mp3", media_type: "audio/mpeg", size_bytes: 6, position, content_url: `${BASE}/read/14/assets/${String(position + 5).repeat(64)}` })) });
    const single = audiobook({ id: "15", book_type: "ebook", progress_url: `${BASE}/read/15/progress`, assets: [file("f".repeat(64), "Only.mobi", 0)] });
    globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [ebook, tracks, single] }) : null)]);
    const first = open(`${BASE}/read/13`);
    expect(await screen.findByText("Choose a file", {}, { timeout: 4000 })).toBeTruthy();
    expect(screen.getByRole("link", { name: "Book (alt).mobi" })).toBeTruthy();
    first.unmount();
    const second = open(`${BASE}/read/14`);
    await screen.findByRole("region", { name: "Offline reading" }, { timeout: 4000 });
    expect(screen.queryByText("Choose a file")).toBeNull();
    second.unmount();
    open(`${BASE}/read/15`);
    await screen.findByRole("region", { name: "Offline reading" }, { timeout: 4000 });
    expect(screen.queryByText("Choose a file")).toBeNull();
  });

  test("lists this browser's downloads with their storage while online", async () => {
    globalThis.fetch = routedFetch([account, publications]);
    open(`${BASE}/read/downloads`);
    const list = await screen.findByRole("list", { name: "Downloads on this device" });
    expect(within(list).getByRole("link", { name: "A Listening Life" }).getAttribute("href")).toBe(`${BASE}/read/8`);
    expect(within(list).getByText("Available offline · 6 bytes")).toBeTruthy();
    expect(screen.getByText(/6 bytes used by 1 download\./)).toBeTruthy();
    expect(screen.getByRole("button", { name: "Remove all my downloads" })).toBeTruthy();
  });

  test("a session that ended shows sign in and hides the offline account", async () => {
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json({ error: "signed_out" }, 401) : null)]);
    open(`${BASE}/read/8`);
    expect(await screen.findByRole("heading", { name: "Sign in to Shelfarr" })).toBeTruthy();
    expect(await downloads.activeAccount(BASE)).toBeNull();
    await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 });
  });
});

describe("/read offline", () => {
  test("opens a downloaded audiobook from this device with the offline notice and a way back to downloads", async () => {
    setCookie(COOKIE, "marker-1");
    window.localStorage.setItem(`shelfarr.read.continuity|${DEPLOYMENT}`, JSON.stringify({ account: ACCOUNT, continuity: "marker-1", confirmedAt: Date.now() }));
    globalThis.fetch = routedFetch([]);
    open(`${BASE}/read/8`);
    expect(await screen.findByRole("heading", { name: "A Listening Life" })).toBeTruthy();
    expect(screen.getByText("Opened from this device")).toBeTruthy();
    expect(screen.getByText(/You're offline\./)).toBeTruthy();
    const back = screen.getByRole("link", { name: /Your downloads/ });
    expect(back.getAttribute("href")).toBe(`${BASE}/read/downloads`);
    expect(back.querySelector(".reader-back-word")?.textContent).toBe("Your downloads");
    expect(back.querySelector(".reader-back-rest")).toBeNull();
  });

  test("the way back from a downloaded audiobook opened on this device leaves at once, with no reading status to wait for", async () => {
    setCookie(COOKIE, "marker-1");
    window.localStorage.setItem(`shelfarr.read.continuity|${DEPLOYMENT}`, JSON.stringify({ account: ACCOUNT, continuity: "marker-1", confirmedAt: Date.now() }));
    globalThis.fetch = routedFetch([]);
    open(`${BASE}/read/8`);
    expect(await screen.findByText("Opened from this device")).toBeTruthy();
    expect(screen.queryByRole("combobox", { name: "Reading status" })).toBeNull();
    const left: string[] = [];
    const assign = spyOn(window.location, "assign").mockImplementation((href: string | URL) => void left.push(String(href)));
    const back = spyOn(window.history, "back").mockImplementation(() => void left.push("back"));
    try {
      await userEvent.click(screen.getByRole("link", { name: "Your downloads" }));
      await waitFor(() => expect(left).toHaveLength(1));
    } finally {
      assign.mockRestore();
      back.mockRestore();
    }
  });

  test("a changed account marker keeps the downloads closed", async () => {
    setCookie(COOKIE, "marker-2");
    window.localStorage.setItem(`shelfarr.read.continuity|${DEPLOYMENT}`, JSON.stringify({ account: ACCOUNT, continuity: "marker-1", confirmedAt: Date.now() }));
    globalThis.fetch = routedFetch([]);
    open(`${BASE}/read/downloads`);
    expect(await screen.findByRole("heading", { name: "Sign in again" })).toBeTruthy();
    expect(screen.queryByText("A Listening Life")).toBeNull();
  });

  test("a download the browser evicted is not opened and is listed as needing a new download", async () => {
    setCookie(COOKIE, "marker-1");
    window.localStorage.setItem(`shelfarr.read.continuity|${DEPLOYMENT}`, JSON.stringify({ account: ACCOUNT, continuity: "marker-1", confirmedAt: Date.now() }));
    await environment.caches.stores.get(MEDIA)?.delete(`${BASE}/read/8/assets/${TRACK}`);
    globalThis.fetch = routedFetch([]);
    open(`${BASE}/read/8`);
    expect(await screen.findByText("This book isn't available on this device. Downloads that are ready are listed below.")).toBeTruthy();
    const list = await screen.findByRole("list", { name: "Downloads on this device" });
    await within(list).findByText("The browser removed part of this download. Download it again.");
    expect(within(list).queryByRole("link", { name: /Listen/ })).toBeNull();
    expect((await downloads.getRecord(KEY))?.publication).toBeNull();
  });
});

describe("/read account changes", () => {
  test("a late answer for the previous account never replaces the account that signed in since", async () => {
    await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 });
    const reply = Promise.withResolvers<Response>();
    globalThis.fetch = (() => reply.promise.then((response) => response.clone())) as unknown as typeof fetch;
    open(`${BASE}/read/downloads`);
    setCookie(COOKIE, "marker-2");
    await downloads.confirmAccount({ base: BASE, account: "9", maxAgeDays: 30 });
    reply.resolve(json(accountAnswer({ continuity: "marker-1" })));
    expect(await screen.findByText(/The signed-in account changed while this page was opening/)).toBeTruthy();
    expect((await downloads.activeAccount(BASE))?.account).toBe("9");
    expect(screen.queryByRole("list", { name: "Downloads on this device" })).toBeNull();
  });

  test("a session revoked elsewhere locks the open reader when the window regains focus", async () => {
    setCookie(COOKIE, "marker-1");
    globalThis.fetch = routedFetch([account, publications]);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json({ error: "signed_out" }, 401) : null)]);
    window.dispatchEvent(new Event("focus"));
    expect(await screen.findByRole("heading", { name: "Your session ended" })).toBeTruthy();
    expect(screen.queryByRole("heading", { name: "A Listening Life" })).toBeNull();
    expect(await downloads.activeAccount(BASE)).toBeNull();
    await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 });
  });

  test("another account signed in elsewhere locks the open reader on focus", async () => {
    setCookie(COOKIE, "marker-1");
    globalThis.fetch = routedFetch([account, publications]);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json(accountAnswer({ account: "9" })) : null)]);
    document.dispatchEvent(new Event("visibilitychange"));
    expect(await screen.findByRole("heading", { name: "The signed-in account changed" })).toBeTruthy();
    expect(screen.queryByRole("heading", { name: "A Listening Life" })).toBeNull();
  });

  test("signing in from the public offline shell goes to the sign-in page", async () => {
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json({ error: "signed_out" }, 401) : null)]);
    open(`${BASE}/read/offline`);
    expect((await screen.findByRole("link", { name: "Sign in" })).getAttribute("href")).toBe(readBoot.sign_in);
    await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 });
  });
});

describe("/read reconnecting", () => {
  test("coming back online refreshes the account's place and sends the waiting place with the renewed form token", async () => {
    setCookie(COOKIE, "marker-1");
    window.localStorage.setItem(`shelfarr.read.continuity|${DEPLOYMENT}`, JSON.stringify({ account: ACCOUNT, continuity: "marker-1", confirmedAt: Date.now() }));
    await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 });
    globalThis.fetch = routedFetch([media]);
    await downloads.download(audiobook());
    await waitFor(async () => expect((await downloads.getRecord(KEY))?.publication).toBeTruthy());
    globalThis.fetch = routedFetch([]);
    open(`${BASE}/read/8`);
    await screen.findByText("Opened from this device");
    const waiting = new ConsumerProgressSync({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", assets: [TRACK], syncDelay: 60_000 });
    waiting.record({ asset_id: TRACK, position_seconds: 4 }, new Date().toISOString());
    void waiting.close();
    const calls: Request[] = [];
    globalThis.fetch = routedFetch(
      [
        account,
        publications,
        (request) => {
          if (request.method !== "PUT") return null;
          if (request.headers.get("X-CSRF-Token") !== "fresh-token") return json({ error: "invalid_csrf" }, 422);
          return json({ progress: { asset_id: TRACK, locator: null, position_seconds: 4, version: 1, observed_at: new Date().toISOString(), updated_at: new Date().toISOString(), client_mutation_id: "c" } });
        },
      ],
      calls,
    );
    window.dispatchEvent(new Event("online"));
    await screen.findByText(/You're back online/);
    await waitFor(() => expect(calls.some((call) => call.method === "PUT" && call.headers.get("X-CSRF-Token") === "fresh-token")).toBe(true), { timeout: 1000 });
    expect(calls.map((call) => `${call.method} ${new URL(call.url).pathname}`)).toContain(`GET ${readBoot.publications}`);
    await screen.findByText("Your place is saved to your account.");
    expect(new ConsumerProgressSync({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", assets: [TRACK] }).waiting).toBe(false);
  });
});

describe("/read marker changes", () => {
  test("a signed-out page stays on the sign-in screen when the marker rotates later", async () => {
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json({ error: "signed_out" }, 401) : null)]);
    open(`${BASE}/read/offline`);
    await screen.findByRole("heading", { name: "Sign in to Shelfarr" });
    setCookie(COOKIE, "refused-again");
    window.dispatchEvent(new Event("focus"));
    document.dispatchEvent(new Event("visibilitychange"));
    expect(reload).not.toHaveBeenCalled();
    reload.mockRestore();
    await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 });
  });

  test("a signed-in page reloads when the marker rotates after it opened", async () => {
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    globalThis.fetch = routedFetch([account, publications]);
    open(`${BASE}/read/downloads`);
    await screen.findByRole("heading", { name: "Downloads" });
    expect(reload).not.toHaveBeenCalled();
    setCookie(COOKIE, "marker-2");
    window.dispatchEvent(new Event("focus"));
    expect(reload).toHaveBeenCalledTimes(1);
    reload.mockRestore();
  });
});
