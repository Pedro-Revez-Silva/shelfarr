import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, test } from "bun:test";
import { StrictMode } from "react";
import { act, fireEvent, render, screen, waitFor } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { ReaderPublication, StoredProgress } from "../src/contract";
import { ConsumerProgressSync, downloads } from "../src/read/classic";
import { ReadApp } from "../src/read/ReadApp";
import { remoteDecision } from "../src/read/ReadReader";
import { ACCOUNT, BASE, COOKIE, DEPLOYMENT, TRACK, accountAnswer, audiobook, installClassicEnvironment, json, readBoot, routedFetch, setCookie, type Environment, type Route } from "./read-helpers";

const realFetch = globalThis.fetch;
let environment: Environment;
const KEY = downloads.recordKey(downloads.scopeOf(DEPLOYMENT, ACCOUNT), "8");
const MARKER = `shelfarr.read.continuity|${DEPLOYMENT}`;
const account: Route = (request) => (new URL(request.url).pathname === readBoot.account ? json(accountAnswer()) : null);
const publications: Route = (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [audiobook()] }) : null);
const media: Route = (request) =>
  new URL(request.url).pathname === `${BASE}/read/8/assets/${TRACK}` ? new Response(new Uint8Array(6), { headers: { "Content-Type": "audio/mpeg", "Content-Length": "6", ETag: `"${TRACK}"` } }) : null;

function place(seconds: number, version: number, asset = TRACK): StoredProgress {
  const now = new Date().toISOString();
  return { asset_id: asset, locator: null, position_seconds: seconds, version, observed_at: now, updated_at: now, client_mutation_id: `server-${version}` };
}

function open(path: string, strict = false) {
  window.history.replaceState(null, "", path);
  document.head.innerHTML = '<meta name="csrf-token" content="">';
  return render(strict ? <StrictMode><ReadApp boot={readBoot} /></StrictMode> : <ReadApp boot={readBoot} />);
}

async function downloadAudiobook() {
  await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
  await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 });
  globalThis.fetch = routedFetch([media]);
  await downloads.download(audiobook());
  await waitFor(async () => expect((await downloads.getRecord(KEY))?.publication).toBeTruthy());
}

beforeAll(() => {
  environment = installClassicEnvironment();
});
afterAll(() => {
  globalThis.fetch = realFetch;
  environment.restore();
});
beforeEach(async () => {
  setCookie(COOKIE, "marker-1");
  await downloads.remove(KEY).catch(() => undefined);
});
afterEach(async () => {
  globalThis.fetch = routedFetch([]);
  await downloads.remove(KEY).catch(() => undefined);
  window.localStorage.clear();
  setCookie(COOKIE, null);
  document.head.innerHTML = "";
});

describe("first download", () => {
  test("keeps the place the account confirmed after the page opened", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    const waiting = new ConsumerProgressSync({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", assets: [TRACK], syncDelay: 60_000 });
    waiting.record({ asset_id: TRACK, position_seconds: 45 }, new Date().toISOString());
    void waiting.close();
    globalThis.fetch = routedFetch([account, publications, media, (request) => (request.method === "PUT" ? json({ progress: place(45, 1) }) : null)]);
    open(`${BASE}/read/8`);
    await screen.findByText("Your place is saved to your account.");
    await userEvent.click(await screen.findByRole("button", { name: "Download" }));
    await screen.findByText(/Available offline · 6 bytes/, {}, { timeout: 4000 });
    expect((await downloads.getRecord(KEY))?.publication?.progress).toMatchObject({ asset_id: TRACK, position_seconds: 45, version: 1 });
  });

  test("is refused when another account confirmed this browser since the page opened", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    globalThis.fetch = routedFetch([account, publications, media]);
    open(`${BASE}/read/8`);
    await screen.findByText("Listen without a connection · 6 bytes");
    setCookie(COOKIE, "marker-2");
    await downloads.confirmAccount({ base: BASE, account: "9", maxAgeDays: 30 });
    await userEvent.click(screen.getByRole("button", { name: "Download" }));
    expect(await screen.findByText("Another account is signed in on this browser.")).toBeTruthy();
    expect((await downloads.activeAccount(BASE))?.account).toBe("9");
    expect(await downloads.getRecord(KEY)).toBeUndefined();
  });
});

describe("signed-out answers", () => {
  test("a late signed-out answer leaves an account confirmed after it was asked", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    window.localStorage.setItem(MARKER, JSON.stringify({ account: ACCOUNT, continuity: "marker-1", confirmedAt: Date.now() - 1000 }));
    const reply = Promise.withResolvers<Response>();
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? reply.promise : null)]);
    open(`${BASE}/read/downloads`);
    await Bun.sleep(5);
    setCookie(COOKIE, "marker-2");
    await downloads.confirmAccount({ base: BASE, account: "9", maxAgeDays: 30 });
    window.localStorage.setItem(MARKER, JSON.stringify({ account: "9", continuity: "marker-2", confirmedAt: Date.now() }));
    await act(async () => reply.resolve(json({ error: "signed_out" }, 401)));
    await screen.findByRole("heading", { name: "Sign in to Shelfarr" });
    expect((await downloads.activeAccount(BASE))?.account).toBe("9");
    expect(JSON.parse(window.localStorage.getItem(MARKER) ?? "{}").account).toBe("9");
  });

  test("a signed-out answer clears an account confirmed before it was asked", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 });
    window.localStorage.setItem(MARKER, JSON.stringify({ account: ACCOUNT, continuity: "marker-1", confirmedAt: Date.now() - 1000 }));
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json({ error: "signed_out" }, 401) : null)]);
    open(`${BASE}/read/downloads`);
    await screen.findByRole("heading", { name: "Sign in to Shelfarr" });
    expect(await downloads.activeAccount(BASE)).toBeNull();
    expect(window.localStorage.getItem(MARKER)).toBeNull();
  });
});

describe("remote places", () => {
  const book: ReaderPublication = {
    id: "8",
    title: "Two formats",
    author: null,
    book_type: "ebook",
    content_kind: "book",
    reading_status: "in_progress",
    assets: [
      { id: "e".repeat(64), filename: "Book.epub", format: "epub", media_type: "application/epub+zip", size_bytes: 10, position: 0, url: `${BASE}/read/8/assets/${"e".repeat(64)}` },
      { id: "p".repeat(64), filename: "Book.pdf", format: "pdf", media_type: "application/pdf", size_bytes: 10, position: 1, url: `${BASE}/read/8/assets/${"p".repeat(64)}` },
    ],
    other_formats: [],
    progress: null,
  };
  const untouched = { moved: false, playing: false, shown: "e".repeat(64) };

  test("a newer place in another file of an untouched book opens that file", () => {
    expect(remoteDecision(book, place(0, 3, "p".repeat(64)), untouched)).toEqual({ kind: "open", asset: book.assets[1] as ReaderPublication["assets"][number] });
  });

  test("a newer place in the open file is shown there", () => {
    expect(remoteDecision(book, place(0, 3, "e".repeat(64)), untouched)).toEqual({ kind: "show" });
  });

  test("a reader who moved, or audio that is playing, is asked instead of moved", () => {
    expect(remoteDecision(book, place(0, 3, "p".repeat(64)), { ...untouched, moved: true })).toEqual({ kind: "ask" });
    expect(remoteDecision(book, place(0, 3, "e".repeat(64)), { ...untouched, playing: true })).toEqual({ kind: "ask" });
    expect(remoteDecision(book, place(0, 3, "x".repeat(64)), untouched)).toEqual({ kind: "ask" });
  });
});

describe("server outages after the account check", () => {
  test("a book that opened from this device because the server failed refreshes its place when the server is back", async () => {
    await downloadAudiobook();
    const calls: Request[] = [];
    globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? new Response(null, { status: 503 }) : null)], calls);
    open(`${BASE}/read/8`);
    expect(await screen.findByText(/this book opened from this device/)).toBeTruthy();
    expect(await screen.findByText("Opened from this device")).toBeTruthy();
    globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [audiobook({ progress: place(3, 2) })] }) : null)], calls);
    window.dispatchEvent(new Event("online"));
    await waitFor(async () => expect((await downloads.getRecord(KEY))?.publication?.progress).toMatchObject({ version: 2, position_seconds: 3 }), { timeout: 3000 });
    expect(screen.queryByText(/this book opened from this device/)).toBeNull();
  });
});

describe("the reader in development mode", () => {
  test("StrictMode's effect replay keeps recording places", async () => {
    globalThis.fetch = routedFetch([account, publications, media]);
    open(`${BASE}/read/8`, true);
    await screen.findByRole("button", { name: "Forward 30 s" });
    const audio = document.querySelector("audio");
    if (!audio) throw new Error("no audio element");
    Object.defineProperty(audio, "duration", { value: 100, configurable: true });
    fireEvent.loadedMetadata(audio);
    const forward = screen.getByRole<HTMLButtonElement>("button", { name: "Forward 30 s" });
    await waitFor(() => expect(forward.disabled).toBe(false));
    fireEvent.click(forward);
    const reopened = new ConsumerProgressSync({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", assets: [TRACK] });
    await waitFor(() => expect(reopened.waiting).toBe(true));
    await reopened.close();
  });
});

describe("the reader page", () => {
  test("saves the reading status without leaving the book and offers a skip link", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="">';
    const calls: Request[] = [];
    globalThis.fetch = routedFetch([account, publications, (request) => (new URL(request.url).pathname === `${BASE}/read/8/reading_status` ? json(audiobook({ reading_status: "finished" })) : null)], calls);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    expect(screen.getByRole("link", { name: "Skip to content" }).getAttribute("href")).toBe("#main");
    await userEvent.selectOptions(screen.getByLabelText("Reading status"), "finished");
    await userEvent.click(screen.getByRole("button", { name: "Save status" }));
    expect(await screen.findByText("Reading status saved. Your saved place is kept.")).toBeTruthy();
    const put = calls.find((call) => call.method === "PUT");
    expect(put?.headers.get("X-CSRF-Token")).toBe("fresh-token");
    expect(await put?.json()).toEqual({ status: "finished" });
  });
});
