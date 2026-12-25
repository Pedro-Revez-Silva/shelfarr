import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, spyOn, test } from "bun:test";
import { StrictMode } from "react";
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import type { ReaderPublication, StoredProgress } from "../src/contract";
import { ConsumerProgressSync, downloads } from "../src/read/classic";
import { ReadApp } from "../src/read/ReadApp";
import { recordDenial } from "../src/read/continuity";
import { keepClassicPresence } from "../src/read/presence";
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
    await Bun.sleep(2);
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
    expect(await screen.findByText(/Shelfarr can.t be reached right now/)).toBeTruthy();
    expect(await screen.findByText("Opened from this device")).toBeTruthy();
    globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [audiobook({ progress: place(3, 2) })] }) : null)], calls);
    window.dispatchEvent(new Event("online"));
    await waitFor(async () => expect((await downloads.getRecord(KEY))?.publication?.progress).toMatchObject({ version: 2, position_seconds: 3 }), { timeout: 3000 });
    expect(screen.queryByText(/Shelfarr can.t be reached right now/)).toBeNull();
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
    expect(screen.queryByRole("button", { name: "Save status" })).toBeNull();
    await userEvent.selectOptions(screen.getByLabelText("Reading status"), "finished");
    expect(await screen.findByText("Reading status saved. Your saved place is kept.")).toBeTruthy();
    const puts = calls.filter((call) => call.method === "PUT");
    expect(puts).toHaveLength(1);
    expect(puts[0]?.headers.get("X-CSRF-Token")).toBe("fresh-token");
    expect(await puts[0]?.json()).toEqual({ status: "finished" });
  });

  test("a reading status error can be dismissed, leaving the status marked as not saved with a way to try again", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="">';
    const calls: Request[] = [];
    globalThis.fetch = routedFetch(
      [
        account,
        publications,
        (request) => (new URL(request.url).pathname === `${BASE}/read/8/reading_status` ? new Response(JSON.stringify({ message: "That status can't be used." }), { status: 422, headers: { "Content-Type": "application/json" } }) : null),
      ],
      calls,
    );
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    await userEvent.selectOptions(screen.getByLabelText("Reading status"), "finished");
    const alert = await screen.findByRole("alert");
    await userEvent.click(within(alert).getByRole("button", { name: "Dismiss" }));
    expect(screen.queryByText("That status can't be used.")).toBeNull();
    expect(document.querySelector(".read-status")?.getAttribute("data-state")).toBe("failed");
    expect((screen.getByLabelText("Reading status") as HTMLSelectElement).value).toBe("finished");
    await userEvent.click(screen.getByRole("button", { name: "The reading status wasn't saved. Try again" }));
    expect((await screen.findByRole("alert")).textContent).toContain("That status can't be used.");
    const puts = calls.filter((call) => call.method === "PUT");
    expect(await Promise.all(puts.map((call) => call.clone().json()))).toEqual([{ status: "finished" }, { status: "finished" }]);
  });

  test("quick changes to the reading status are saved one after another, so the last choice is the one kept", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="">';
    const calls: Request[] = [];
    const answers: { status: string; release: () => void }[] = [];
    globalThis.fetch = routedFetch(
      [
        account,
        publications,
        (request) => {
          if (new URL(request.url).pathname !== `${BASE}/read/8/reading_status`) return null;
          return (async () => {
            const { status } = (await request.clone().json()) as { status: string };
            await new Promise<void>((release) => answers.push({ status, release }));
            return json(audiobook({ reading_status: status as "in_progress" }));
          })();
        },
      ],
      calls,
    );
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    const field = screen.getByLabelText("Reading status");
    await userEvent.selectOptions(field, "in_progress");
    await userEvent.selectOptions(field, "unread");
    await userEvent.selectOptions(field, "finished");
    await waitFor(() => expect(answers.map((answer) => answer.status)).toEqual(["in_progress"]));
    expect(screen.queryByText("Reading status saved. Your saved place is kept.")).toBeNull();
    answers[0]!.release();
    await waitFor(() => expect(answers.map((answer) => answer.status)).toEqual(["in_progress", "finished"]));
    expect(screen.queryByText("Reading status saved. Your saved place is kept.")).toBeNull();
    answers[1]!.release();
    expect(await screen.findByText("Reading status saved. Your saved place is kept.")).toBeTruthy();
    const puts = calls.filter((call) => call.method === "PUT");
    expect(await Promise.all(puts.map((call) => call.clone().json()))).toEqual([{ status: "in_progress" }, { status: "finished" }]);
    expect((field as HTMLSelectElement).value).toBe("finished");
  });

  test("a status chosen just before leaving the book is saved before the page goes", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="">';
    const calls: Request[] = [];
    const answers: (() => void)[] = [];
    globalThis.fetch = routedFetch(
      [
        account,
        publications,
        (request) => {
          if (new URL(request.url).pathname !== `${BASE}/read/8/reading_status`) return null;
          return (async () => {
            await new Promise<void>((release) => answers.push(release));
            return json(audiobook({ reading_status: "finished" }));
          })();
        },
      ],
      calls,
    );
    const left: string[] = [];
    const assign = spyOn(window.location, "assign").mockImplementation((href: string | URL) => void left.push(String(href)));
    const back = spyOn(window.history, "back").mockImplementation(() => void left.push("back"));
    try {
      open(`${BASE}/read/8`);
      await screen.findByRole("heading", { name: "A Listening Life" });
      const field = screen.getByLabelText("Reading status");
      await userEvent.selectOptions(field, "in_progress");
      await userEvent.selectOptions(field, "finished");
      await waitFor(() => expect(answers).toHaveLength(1));
      await userEvent.click(screen.getByRole("link", { name: /^Back/ }));
      await new Promise((resolve) => setTimeout(resolve, 20));
      expect(left).toEqual([]);
      answers[0]!();
      await waitFor(() => expect(answers).toHaveLength(2));
      expect(left).toEqual([]);
      answers[1]!();
      await waitFor(() => expect(left).toHaveLength(1));
      const puts = calls.filter((call) => call.method === "PUT");
      expect(await Promise.all(puts.map((call) => call.clone().json()))).toEqual([{ status: "in_progress" }, { status: "finished" }]);
    } finally {
      assign.mockRestore();
      back.mockRestore();
    }
  });

  test("closing the page while the reading status isn't saved asks first, and stops asking once it is", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="">';
    let refuse = true;
    globalThis.fetch = routedFetch([
      account,
      publications,
      (request) => {
        if (new URL(request.url).pathname !== `${BASE}/read/8/reading_status`) return null;
        return refuse ? new Response(JSON.stringify({ message: "That status can't be used." }), { status: 422, headers: { "Content-Type": "application/json" } }) : json(audiobook({ reading_status: "finished" }));
      },
    ]);
    const leaving = () => {
      const event = new Event("beforeunload", { cancelable: true });
      window.dispatchEvent(event);
      return event.defaultPrevented;
    };
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    expect(leaving()).toBe(false);
    await userEvent.selectOptions(screen.getByLabelText("Reading status"), "finished");
    await screen.findByRole("alert");
    expect(leaving()).toBe(true);
    await userEvent.click(screen.getByRole("button", { name: "Dismiss" }));
    expect(leaving()).toBe(true);
    const saved = window.localStorage.getItem(MARKER);
    window.localStorage.removeItem(MARKER);
    expect(leaving()).toBe(true);
    if (saved !== null) window.localStorage.setItem(MARKER, saved);
    refuse = false;
    await userEvent.click(screen.getByRole("button", { name: "The reading status wasn't saved. Try again" }));
    await screen.findByText("Reading status saved. Your saved place is kept.");
    expect(leaving()).toBe(false);
  });

  test("a reload forced by another tab's sign-in is not held up by a reading status that wasn't saved, and a later close still asks", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="">';
    globalThis.fetch = routedFetch([
      account,
      publications,
      (request) => (new URL(request.url).pathname === `${BASE}/read/8/reading_status` ? new Response(JSON.stringify({ message: "That status can't be used." }), { status: 422, headers: { "Content-Type": "application/json" } }) : null),
    ]);
    const leaving = () => {
      const event = new Event("beforeunload", { cancelable: true });
      window.dispatchEvent(event);
      return event.defaultPrevented;
    };
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    await userEvent.selectOptions(screen.getByLabelText("Reading status"), "finished");
    await screen.findByRole("alert");
    expect(leaving()).toBe(true);
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    try {
      window.localStorage.setItem(MARKER, JSON.stringify({ account: ACCOUNT, continuity: "marker-2", confirmedAt: Date.now() }));
      setCookie(COOKIE, "marker-2");
      document.dispatchEvent(new Event("visibilitychange"));
      expect(reload).toHaveBeenCalledTimes(1);
      expect(leaving()).toBe(false);
      await new Promise((resolve) => setTimeout(resolve, 0));
      const timers = spyOn(globalThis, "setTimeout");
      try {
        expect(leaving()).toBe(true);
        expect(timers).not.toHaveBeenCalled();
      } finally {
        timers.mockRestore();
      }
    } finally {
      reload.mockRestore();
    }
  });

  test("a reading status that couldn't reach the server, or met an ended session or a broken answer, says which", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="">';
    let answer: () => Response | null = () => null;
    globalThis.fetch = routedFetch([account, publications, (request) => (new URL(request.url).pathname === `${BASE}/read/8/reading_status` ? answer() : null)]);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    const field = screen.getByLabelText("Reading status");
    await userEvent.selectOptions(field, "in_progress");
    await waitFor(() => expect(screen.getByRole("alert").textContent).toContain("The status wasn't saved. Check your connection, then try again."));
    answer = () => new Response(null, { status: 401 });
    await userEvent.selectOptions(field, "finished");
    await waitFor(() => expect(screen.getByRole("alert").textContent).toContain("Sign in again to save the status."));
    answer = () => new Response("Oops", { status: 500 });
    await userEvent.selectOptions(field, "unread");
    await waitFor(() => expect(screen.getByRole("alert").textContent).toContain("The status wasn't saved. Reload the page and try again."));
    answer = () => Object.defineProperty(new Response(null, { status: 302 }), "type", { value: "opaqueredirect" });
    await userEvent.selectOptions(field, "in_progress");
    await waitFor(() => expect(screen.getByRole("alert").textContent).toContain("Sign in again to save the status."));
  });

  test("a reading status that wasn't saved says why and saves the same choice again on request", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="">';
    const calls: Request[] = [];
    let refuse = true;
    globalThis.fetch = routedFetch(
      [
        account,
        publications,
        (request) => {
          if (new URL(request.url).pathname !== `${BASE}/read/8/reading_status`) return null;
          if (!refuse) return json(audiobook({ reading_status: "in_progress" }));
          return new Response(JSON.stringify({ message: "That status can't be used." }), { status: 422, headers: { "Content-Type": "application/json" } });
        },
      ],
      calls,
    );
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    await userEvent.selectOptions(screen.getByLabelText("Reading status"), "in_progress");
    expect((await screen.findByRole("alert")).textContent).toContain("That status can't be used.");
    expect((screen.getByLabelText("Reading status") as HTMLSelectElement).value).toBe("in_progress");
    refuse = false;
    await userEvent.click(screen.getByRole("button", { name: "Try again" }));
    expect(await screen.findByText("Reading status saved. Your saved place is kept.")).toBeTruthy();
    expect(screen.queryByText("That status can't be used.")).toBeNull();
    const puts = calls.filter((call) => call.method === "PUT");
    expect(await Promise.all(puts.map((call) => call.clone().json()))).toEqual([{ status: "in_progress" }, { status: "in_progress" }]);
  });
});

describe("reconnecting as another account", () => {
  test("a reader that opened from this device during an outage reloads when the server is back with a different account", async () => {
    await downloadAudiobook();
    globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? new Response(null, { status: 503 }) : null)]);
    open(`${BASE}/read/8`);
    expect(await screen.findByText("Opened from this device")).toBeTruthy();
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    try {
      globalThis.fetch = routedFetch([
        (request) => (new URL(request.url).pathname === readBoot.account ? json(accountAnswer({ account: "9" })) : null),
        (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: "9", missing: [], publications: [audiobook()] }) : null),
      ]);
      await act(async () => window.dispatchEvent(new Event("online")));
      await waitFor(() => expect(reload).toHaveBeenCalledTimes(1));
    } finally {
      reload.mockRestore();
    }
  });
});

describe("re-check regressions", () => {
  test("the outage state stays until the book's publication answers again, then its place refreshes", async () => {
    await downloadAudiobook();
    let requests = 0;
    let recovered = false;
    globalThis.fetch = routedFetch([
      account,
      (request) => {
        if (new URL(request.url).pathname !== readBoot.publications) return null;
        requests += 1;
        return recovered ? json({ account: ACCOUNT, missing: [], publications: [audiobook({ progress: place(30, 2) })] }) : new Response(null, { status: 503 });
      },
    ]);
    open(`${BASE}/read/8`);
    await screen.findByText("Opened from this device");
    await act(async () => window.dispatchEvent(new Event("online")));
    await waitFor(() => expect(requests).toBe(2));
    expect(screen.getByText(/Shelfarr can.t be reached right now/)).toBeTruthy();
    recovered = true;
    await act(async () => window.dispatchEvent(new Event("online")));
    await waitFor(async () => expect((await downloads.getRecord(KEY))?.publication?.progress).toMatchObject({ version: 2, position_seconds: 30 }), { timeout: 3000 });
    expect(screen.queryByText(/Shelfarr can.t be reached right now/)).toBeNull();
  });

  test("a title with no download opens online from the same response that ended the outage", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    let recovered = false;
    let requests = 0;
    globalThis.fetch = routedFetch([
      account,
      (request) => {
        if (new URL(request.url).pathname !== readBoot.publications) return null;
        requests += 1;
        return recovered && requests === 2 ? json({ account: ACCOUNT, missing: [], publications: [audiobook()] }) : new Response(null, { status: 503 });
      },
    ]);
    open(`${BASE}/read/8`);
    await screen.findByText(/This book isn't available on this device/);
    recovered = true;
    await act(async () => window.dispatchEvent(new Event("online")));
    expect(await screen.findByRole("heading", { name: "A Listening Life" })).toBeTruthy();
    expect(await screen.findByText("Listen without a connection · 6 bytes")).toBeTruthy();
    expect(requests).toBe(2);
  });

  test("the reconnect response that ended the outage is the one whose place is saved, with no second request", async () => {
    await downloadAudiobook();
    await downloads.rememberProgress(KEY, place(12, 1), "in_progress");
    window.localStorage.setItem(MARKER, JSON.stringify({ account: ACCOUNT, continuity: "marker-1", confirmedAt: Date.now() }));
    let requests = 0;
    globalThis.fetch = routedFetch([]);
    open(`${BASE}/read/8`);
    await screen.findByText("Opened from this device");
    globalThis.fetch = routedFetch([
      account,
      (request) => {
        if (new URL(request.url).pathname !== readBoot.publications) return null;
        requests += 1;
        return requests === 1 ? json({ account: ACCOUNT, missing: [], publications: [audiobook({ progress: place(95, 2) })] }) : new Response(null, { status: 503 });
      },
    ]);
    await act(async () => window.dispatchEvent(new Event("online")));
    await screen.findByText(/You're back online/);
    await waitFor(async () => expect((await downloads.getRecord(KEY))?.publication?.progress).toMatchObject({ version: 2, position_seconds: 95 }));
    await Bun.sleep(20);
    expect(requests).toBe(1);
  });

  test("a place the server confirms while Download is preparing is kept in the new download", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    const sizeCheck = Promise.withResolvers<void>();
    const sizeAnswer = Promise.withResolvers<Record<string, number>>();
    const original = Object.getOwnPropertyDescriptor(navigator, "storage");
    Object.defineProperty(navigator, "storage", {
      configurable: true,
      value: {
        estimate: async () => {
          sizeCheck.resolve();
          return sizeAnswer.promise;
        },
      },
    });
    const putStarted = Promise.withResolvers<void>();
    const confirmed = Promise.withResolvers<Response>();
    try {
      globalThis.fetch = routedFetch([
        account,
        publications,
        media,
        (request) => {
          if (request.method !== "PUT") return null;
          putStarted.resolve();
          return confirmed.promise;
        },
      ]);
      open(`${BASE}/read/8`);
      const player = await screen.findByLabelText("Audiobook player");
      const audio = player.querySelector("audio");
      if (!audio) throw new Error("no audio element");
      Object.defineProperty(audio, "duration", { value: 100, configurable: true });
      fireEvent.loadedMetadata(audio);
      const forward = screen.getByRole<HTMLButtonElement>("button", { name: "Forward 30 s" });
      await waitFor(() => expect(forward.disabled).toBe(false));
      fireEvent.click(forward);
      await putStarted.promise;
      await userEvent.click(await screen.findByRole("button", { name: "Download" }));
      await sizeCheck.promise;
      await act(async () => confirmed.resolve(json({ progress: place(30, 1) })));
      await screen.findByText("Your place is saved to your account.");
      await act(async () => sizeAnswer.resolve({}));
      await screen.findByText(/Available offline · 6 bytes/, {}, { timeout: 4000 });
      expect((await downloads.getRecord(KEY))?.publication?.progress).toMatchObject({ version: 1, position_seconds: 30 });
    } finally {
      sizeAnswer.resolve({});
      if (original) Object.defineProperty(navigator, "storage", original);
      else Reflect.deleteProperty(navigator, "storage");
    }
  });

  test("a signed-out answer is acted on after one request when the marker it was sent with is unchanged", async () => {
    const calls: Request[] = [];
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json({ error: "signed_out" }, 401) : null)], calls);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "Sign in to Shelfarr" });
    expect(calls.map((call) => new URL(call.url).pathname)).toEqual([readBoot.account]);
  });

  test("a signed-out answer delayed past a newer sign-in is disregarded and the newer account keeps its offline access", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    const delayed = Promise.withResolvers<Response>();
    let asked = 0;
    globalThis.fetch = routedFetch([
      (request) => {
        if (new URL(request.url).pathname !== readBoot.account) return null;
        asked += 1;
        return asked === 1 ? delayed.promise : json(accountAnswer({ account: "9", continuity: "marker-2" }));
      },
    ]);
    open(`${BASE}/read/downloads`);
    await waitFor(() => expect(asked).toBe(1));
    setCookie(COOKIE, "marker-2");
    await downloads.confirmAccount({ base: BASE, account: "9", maxAgeDays: 30 });
    window.localStorage.setItem(MARKER, JSON.stringify({ account: "9", continuity: "marker-2", confirmedAt: Date.now() }));
    await act(async () => delayed.resolve(json({ error: "signed_out" }, 401)));
    expect(await screen.findByRole("heading", { name: "Downloads" })).toBeTruthy();
    expect(screen.queryByRole("heading", { name: "Sign in to Shelfarr" })).toBeNull();
    expect((await downloads.activeAccount(BASE))?.account).toBe("9");
    expect(JSON.parse(window.localStorage.getItem(MARKER) ?? "{}")).toMatchObject({ account: "9", continuity: "marker-2" });
  });

  test("opening an existing download online stores the account's newer place for the next offline visit", async () => {
    await downloadAudiobook();
    expect((await downloads.getRecord(KEY))?.publication?.progress).toBeNull();
    const calls: Request[] = [];
    globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [audiobook({ progress: place(95, 2) })] }) : null)], calls);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    await waitFor(async () => expect((await downloads.getRecord(KEY))?.publication?.progress).toMatchObject({ version: 2, position_seconds: 95 }));
    expect(calls.some((call) => call.method === "PUT")).toBe(false);
  });

  test("opening online never lowers a newer place already in the download", async () => {
    await downloadAudiobook();
    await downloads.rememberProgress(KEY, place(140, 3), "in_progress");
    globalThis.fetch = routedFetch([account, (request) => (new URL(request.url).pathname === readBoot.publications ? json({ account: ACCOUNT, missing: [], publications: [audiobook({ progress: place(95, 2) })] }) : null)]);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    await Bun.sleep(20);
    expect((await downloads.getRecord(KEY))?.publication?.progress).toMatchObject({ version: 3, position_seconds: 140 });
  });

  test("a sign-out confirmation in the same millisecond as a newer confirmation leaves it in place", async () => {
    const now = spyOn(Date, "now").mockReturnValue(1_800_000_000_000);
    await downloads.confirmAccount({ base: BASE, account: "9", maxAgeDays: 30 });
    expect(await downloads.clearAccount(BASE, 1_800_000_000_000)).toBe(false);
    expect((await downloads.activeAccount(BASE))?.account).toBe("9");
    expect(await downloads.clearAccount(BASE, 1_800_000_000_001)).toBe(true);
    now.mockRestore();
  });
});

describe("shared denial of a signed-out session marker", () => {
  const tabs = (first: Route, second: Route) => {
    let calls = 0;
    return (request: Request) => {
      if (new URL(request.url).pathname !== readBoot.account) return null;
      calls += 1;
      return calls === 1 ? first(request) : second(request);
    };
  };

  test("a delayed success sent before another tab's sign-out cannot restore offline access", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 });
    window.localStorage.setItem(MARKER, JSON.stringify({ account: ACCOUNT, continuity: "marker-1", confirmedAt: Date.now() - 1000 }));
    await Bun.sleep(2);
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    const held = Promise.withResolvers<Response>();
    globalThis.fetch = routedFetch([tabs(() => held.promise, () => json({ error: "signed_out" }, 401))]);
    open(`${BASE}/read/downloads`);
    const second = render(<ReadApp boot={readBoot} />);
    await waitFor(() => expect(second.container.textContent).toContain("Sign in to Shelfarr"));
    expect(await downloads.activeAccount(BASE)).toBeNull();
    await act(async () => held.resolve(json(accountAnswer())));
    await waitFor(() => expect(reload).toHaveBeenCalled());
    expect(await downloads.activeAccount(BASE)).toBeNull();
    expect(window.localStorage.getItem(MARKER)).toBeNull();
    reload.mockRestore();
  });

  test("a sign-out sent before another tab's success but seen after it hides the downloads offline", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    const held = Promise.withResolvers<Response>();
    globalThis.fetch = routedFetch([tabs(() => held.promise, () => json(accountAnswer())), publications]);
    const refused = open(`${BASE}/read/downloads`);
    await Bun.sleep(2);
    const granted = render(<ReadApp boot={readBoot} />);
    await waitFor(() => expect(granted.container.textContent).toContain("Downloads"));
    expect((await downloads.activeAccount(BASE))?.account).toBe(ACCOUNT);
    await act(async () => held.resolve(json({ error: "signed_out" }, 401)));
    await waitFor(() => expect(refused.container.textContent).toContain("Sign in to Shelfarr"));
    expect((await downloads.activeAccount(BASE))?.account).toBe(ACCOUNT);
    globalThis.fetch = routedFetch([]);
    const offline = render(<ReadApp boot={readBoot} />);
    await waitFor(() => expect(offline.container.textContent).toContain("Sign in again"));
  });

  test("a real sign-in with a new marker after the denial confirms and opens offline again", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json({ error: "signed_out" }, 401) : null)]);
    const first = open(`${BASE}/read/downloads`);
    await waitFor(() => expect(first.container.textContent).toContain("Sign in to Shelfarr"));
    first.unmount();
    setCookie(COOKIE, "marker-2");
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json(accountAnswer({ continuity: "marker-2" })) : null)]);
    const signedIn = render(<ReadApp boot={readBoot} />);
    await waitFor(() => expect(signedIn.container.textContent).toContain("Downloads"));
    expect((await downloads.activeAccount(BASE))?.account).toBe(ACCOUNT);
    signedIn.unmount();
    globalThis.fetch = routedFetch([]);
    const offline = render(<ReadApp boot={readBoot} />);
    await waitFor(() => expect(offline.container.textContent).toContain("You're offline"));
  });

  test("on a device that never had a marker, a held success that sets the first marker after a sign-out stays denied until a real sign-in", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    setCookie(COOKIE, null);
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    const held = Promise.withResolvers<Response>();
    globalThis.fetch = routedFetch([tabs(() => held.promise, () => json({ error: "signed_out" }, 401))]);
    open(`${BASE}/read/downloads`);
    const second = render(<ReadApp boot={readBoot} />);
    await waitFor(() => expect(second.container.textContent).toContain("Sign in to Shelfarr"));
    setCookie(`${COOKIE}_initial`, "seed-1");
    await act(async () => held.resolve(json(accountAnswer({ continuity: "seed-1" }))));
    await waitFor(() => expect(reload).toHaveBeenCalled());
    expect(await downloads.activeAccount(BASE)).toBeNull();
    expect(window.localStorage.getItem(MARKER)).toBeNull();
    reload.mockClear();
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json(accountAnswer({ continuity: "seed-1" })) : null)]);
    const fresh = render(<ReadApp boot={readBoot} />);
    await waitFor(() => expect(reload).toHaveBeenCalled());
    fresh.unmount();
    expect(await downloads.activeAccount(BASE)).toBeNull();
    setCookie(COOKIE, "marker-3");
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json(accountAnswer({ continuity: "marker-3" })) : null)]);
    const signedIn = render(<ReadApp boot={readBoot} />);
    await waitFor(() => expect(signedIn.container.textContent).toContain("Downloads"));
    expect((await downloads.activeAccount(BASE))?.account).toBe(ACCOUNT);
    setCookie(`${COOKIE}_initial`, null);
    reload.mockRestore();
  });

  test("Library presence refuses a success echoing a marker a /read page saw signed out", async () => {
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json({ error: "signed_out" }, 401) : null)]);
    const page = open(`${BASE}/read/downloads`);
    await waitFor(() => expect(page.container.textContent).toContain("Sign in to Shelfarr"));
    globalThis.fetch = routedFetch([account]);
    const links = { base: BASE, account: readBoot.account, publications: readBoot.publications, downloads: readBoot.downloads, continuity_cookie: COOKIE };
    expect(await keepClassicPresence({ links, account: ACCOUNT })).toEqual({ confirmed: false, flushed: [] });
    expect(await downloads.activeAccount(BASE)).toBeNull();
  });
});

describe("open pages and a sign-out seen by another tab", () => {
  const deniedKey = `shelfarr.read.denied|${DEPLOYMENT}`;
  const continuity = { cookie: COOKIE, deployment: DEPLOYMENT };

  test("an open reader reloads exactly once when another tab records a sign-out for its marker", async () => {
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    globalThis.fetch = routedFetch([account, publications]);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    globalThis.fetch = routedFetch([]);
    recordDenial(continuity, "marker-1");
    window.dispatchEvent(new StorageEvent("storage", { key: deniedKey }));
    expect(reload).toHaveBeenCalledTimes(1);
    window.dispatchEvent(new StorageEvent("storage", { key: deniedKey }));
    window.dispatchEvent(new Event("focus"));
    expect(reload).toHaveBeenCalledTimes(1);
    reload.mockRestore();
  });

  test("without a storage event the open reader still reloads on its next focus", async () => {
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    globalThis.fetch = routedFetch([account, publications]);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    globalThis.fetch = routedFetch([]);
    recordDenial(continuity, "marker-1");
    expect(reload).not.toHaveBeenCalled();
    window.dispatchEvent(new Event("focus"));
    expect(reload).toHaveBeenCalledTimes(1);
    reload.mockRestore();
  });

  test("a sign-out recorded for another marker leaves the open reader alone", async () => {
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    setCookie(COOKIE, "marker-2");
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === readBoot.account ? json(accountAnswer({ continuity: "marker-2" })) : null), publications]);
    open(`${BASE}/read/8`);
    await screen.findByRole("heading", { name: "A Listening Life" });
    globalThis.fetch = routedFetch([]);
    recordDenial(continuity, "marker-1");
    window.dispatchEvent(new StorageEvent("storage", { key: deniedKey }));
    window.dispatchEvent(new Event("focus"));
    expect(reload).not.toHaveBeenCalled();
    expect(screen.getByRole("heading", { name: "A Listening Life" })).toBeTruthy();
    reload.mockRestore();
  });

  test("two open readers: one tab's refused check is recorded and each tab reloads exactly once, including the one that could not reach the server", async () => {
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    globalThis.fetch = routedFetch([account, publications]);
    const first = open(`${BASE}/read/8`);
    await waitFor(() => expect(first.container.textContent).toContain("A Listening Life"));
    const second = render(<ReadApp boot={readBoot} />);
    await waitFor(() => expect(second.container.textContent).toContain("A Listening Life"));
    let checks = 0;
    globalThis.fetch = routedFetch([
      (request) => {
        if (new URL(request.url).pathname !== readBoot.account) return null;
        checks += 1;
        return checks === 1 ? json({ error: "signed_out" }, 401) : null;
      },
    ]);
    window.dispatchEvent(new Event("focus"));
    await waitFor(() => expect(second.container.textContent + first.container.textContent).toContain("Your session ended"));
    window.dispatchEvent(new StorageEvent("storage", { key: deniedKey }));
    await waitFor(() => expect(reload).toHaveBeenCalledTimes(2));
    window.dispatchEvent(new StorageEvent("storage", { key: deniedKey }));
    window.dispatchEvent(new Event("focus"));
    await Bun.sleep(20);
    expect(reload).toHaveBeenCalledTimes(2);
    reload.mockRestore();
  });
});
