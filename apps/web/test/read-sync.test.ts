import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import type { ReaderPublication, ReadLinks, StoredProgress } from "../src/contract";
import { ConsumerProgressSync, downloads } from "../src/read/classic";
import { markerAllows, rememberMarker } from "../src/read/continuity";
import { keepClassicPresence, sessionUnchanged, waitingPublications } from "../src/read/presence";
import { AccountGuard } from "../src/api/account-guard";
import { ClassicProgress } from "../src/read/progress";
import { readerPublication, parseClassicPublication } from "../src/read/publication";
import { readRoute } from "../src/read/ReadApp";
import { ACCOUNT, BASE, COOKIE, DEPLOYMENT, TRACK, accountAnswer, audiobook, installClassicEnvironment, json, routedFetch, setCookie, type Environment } from "./read-helpers";

const realFetch = globalThis.fetch;
let environment: Environment;

beforeAll(() => {
  environment = installClassicEnvironment();
});
afterAll(() => {
  globalThis.fetch = realFetch;
  environment.restore();
});
afterEach(() => {
  globalThis.fetch = routedFetch([]);
  document.head.innerHTML = "";
  window.localStorage.clear();
  setCookie(COOKIE, null);
  setCookie(`${COOKIE}_initial`, null);
});

const links: ReadLinks = { base: BASE, account: `${BASE}/read/offline/account`, publications: `${BASE}/read/offline/publications`, downloads: `${BASE}/read/downloads`, continuity_cookie: COOKIE };
const OUTBOX = `${["shelfarr.progress.v1", DEPLOYMENT, ACCOUNT, "8"].map(encodeURIComponent).join("|")}|`;

function stored(version: number, seconds: number, observedAt: string): StoredProgress {
  return { asset_id: TRACK, locator: null, position_seconds: seconds, version, observed_at: observedAt, updated_at: observedAt, client_mutation_id: `server-${version}` };
}

function outboxKeys(): string[] {
  return Object.keys(window.localStorage).filter((key) => key.startsWith(OUTBOX));
}

describe("addresses", () => {
  test("every /read page under the deployment path resolves to its view", () => {
    expect(readRoute("/sub/read/8", BASE)).toEqual({ kind: "reader", id: "8" });
    expect(readRoute("/sub/read/8/", BASE)).toEqual({ kind: "reader", id: "8" });
    expect(readRoute("/sub/read/downloads", BASE)).toEqual({ kind: "downloads" });
    expect(readRoute("/sub/read/offline", BASE)).toEqual({ kind: "home" });
    expect(readRoute("/sub/read", BASE)).toEqual({ kind: "home" });
    expect(readRoute("/sub/read/0", BASE)).toEqual({ kind: "home" });
  });
});

describe("classic publications", () => {
  test("a server publication and its saved download snapshot open as the same reader publication", () => {
    const server = parseClassicPublication(audiobook({ progress: stored(3, 12, "2026-11-01T10:00:00Z") }));
    const saved = parseClassicPublication(downloads.snapshot(audiobook({ progress: stored(3, 12, "2026-11-01T10:00:00Z") })));
    const expected: ReaderPublication = {
      id: "8",
      title: "A Listening Life",
      author: "Ada Voice",
      book_type: "audiobook",
      content_kind: "book",
      reading_status: "unread",
      assets: [{ id: TRACK, filename: "Part 1.mp3", format: "mp3", media_type: "audio/mpeg", size_bytes: 6, position: 0, url: `${BASE}/read/8/assets/${TRACK}` }],
      other_formats: [],
      progress: stored(3, 12, "2026-11-01T10:00:00Z"),
      cover_style: "stone",
    };
    expect(readerPublication(server)).toEqual(expected);
    expect(readerPublication(saved)).toEqual(expected);
  });

  test("a safe cover reaches the player, and a cover or style it can't use is left out without refusing the book", () => {
    const covered = readerPublication(parseClassicPublication(audiobook({ cover_url: "https://covers.example.test/listening.jpg", cover_style: "plum" })));
    expect([covered.cover_url, covered.cover_style]).toEqual(["https://covers.example.test/listening.jpg", "plum"]);
    const unsafe = readerPublication(parseClassicPublication(audiobook({ cover_url: "http://covers.example.test/listening.jpg", cover_style: "neon" })));
    expect(["cover_url" in unsafe, "cover_style" in unsafe]).toEqual([false, false]);
    expect(readerPublication(parseClassicPublication(downloads.snapshot(audiobook({ cover_url: "https://covers.example.test/listening.jpg" })))).cover_url).toBeUndefined();
  });
});

describe("the classic outbox behind the reader", () => {
  test("a place reached offline is stored under the classic keys and reported as waiting", async () => {
    globalThis.fetch = routedFetch([]);
    const progress = new ClassicProgress({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", saved: null, assets: [TRACK], syncDelay: 0 });
    const observedAt = progress.record({ asset_id: TRACK, position_seconds: 42 }, Date.parse("2026-11-02T09:00:00Z"));
    expect(observedAt).toBe("2026-11-02T09:00:00.000Z");
    expect(outboxKeys().length).toBe(1);
    await progress.drain(200);
    expect(progress.getStatus()).toEqual({ kind: "offline" });
    expect(progress.waiting).toBe(true);
    progress.stop();
    await Bun.sleep(1);
  });

  test("a waiting local place beats an older server place when reopening", async () => {
    const local = new ConsumerProgressSync({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", assets: [TRACK], syncDelay: 60_000 });
    local.record({ asset_id: TRACK, position_seconds: 90 }, "2026-11-02T09:00:00.000Z");
    void local.close();
    const progress = new ClassicProgress({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", saved: stored(2, 10, "2026-11-01T09:00:00Z"), assets: [TRACK] });
    expect(progress.restore(stored(2, 10, "2026-11-01T09:00:00Z"))).toEqual({ place: { asset_id: TRACK, position_seconds: 90 }, observedAt: "2026-11-02T09:00:00.000Z", local: true });
    progress.stop();
    await Bun.sleep(1);
  });

  test("an accepted place is sent with the account header and form token, and reported to the download", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="form-token">';
    const calls: Request[] = [];
    const confirmed: StoredProgress[] = [];
    globalThis.fetch = routedFetch([(request) => (request.method === "PUT" ? json({ progress: stored(4, 42, "2026-11-02T09:00:00.000Z") }) : null)], calls);
    const progress = new ClassicProgress({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", saved: null, assets: [TRACK], confirmed: (value) => confirmed.push(value) });
    progress.record({ asset_id: TRACK, position_seconds: 42 }, Date.parse("2026-11-02T09:00:00Z"));
    await progress.drain(500);
    expect(calls.map((call) => [call.method, new URL(call.url).pathname, call.headers.get("X-Shelfarr-Account"), call.headers.get("X-CSRF-Token")])).toEqual([["PUT", `${BASE}/read/8/progress`, ACCOUNT, "form-token"]]);
    expect(await calls[0]?.json()).toMatchObject({ asset_id: TRACK, position_seconds: 42, observed_at: "2026-11-02T09:00:00.000Z", expected_version: 0 });
    expect(progress.getStatus()).toEqual({ kind: "saved" });
    expect(confirmed).toEqual([stored(4, 42, "2026-11-02T09:00:00.000Z")]);
    expect(outboxKeys().every((key) => key.includes("|f."))).toBe(true);
    progress.stop();
    await Bun.sleep(1);
  });
});

describe("Library presence", () => {
  test("landing in the Library sends a place left waiting by an earlier offline visit", async () => {
    document.head.innerHTML = '<meta name="csrf-token" content="library-token">';
    const waiting = new ConsumerProgressSync({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", assets: [TRACK], syncDelay: 60_000 });
    waiting.record({ asset_id: TRACK, position_seconds: 75 }, "2026-11-02T09:00:00.000Z");
    void waiting.close();
    expect(waitingPublications(window.localStorage, DEPLOYMENT, ACCOUNT)).toEqual(["8"]);
    const calls: Request[] = [];
    globalThis.fetch = routedFetch(
      [
        (request) => (new URL(request.url).pathname === links.account ? json(accountAnswer()) : null),
        (request) => (new URL(request.url).pathname === links.publications ? json({ account: ACCOUNT, missing: [], publications: [audiobook()] }) : null),
        (request) => (request.method === "PUT" ? json({ progress: stored(5, 75, "2026-11-02T09:00:00.000Z") }) : null),
      ],
      calls,
    );
    await navigator.serviceWorker.register(`${BASE}/read-offline-worker.js`);
    await downloads.confirmAccount({ base: BASE, account: "9", maxAgeDays: 30 });
    const result = await keepClassicPresence({ links, account: ACCOUNT });
    expect(result).toEqual({ confirmed: true, flushed: ["8"] });
    expect((await downloads.activeAccount(BASE))?.account).toBe(ACCOUNT);
    const put = calls.find((call) => call.method === "PUT");
    expect(put?.headers.get("X-CSRF-Token")).toBe("library-token");
    expect(await put?.json()).toMatchObject({ asset_id: TRACK, position_seconds: 75, observed_at: "2026-11-02T09:00:00.000Z" });
    expect(calls.map((call) => `${call.method} ${new URL(call.url).pathname}${new URL(call.url).search}`)).toEqual([`GET ${links.account}?continuity=1`, `GET ${links.publications}?ids=8`, `PUT ${BASE}/read/8/progress`]);
    expect(new ConsumerProgressSync({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", assets: [TRACK] }).waiting).toBe(false);
  });

  test("another signed-in account never sends this account's waiting places", async () => {
    const waiting = new ConsumerProgressSync({ url: `${BASE}/read/8/progress`, account: ACCOUNT, base: BASE, publication: "8", assets: [TRACK], syncDelay: 60_000 });
    waiting.record({ asset_id: TRACK, position_seconds: 75 }, "2026-11-02T09:00:00.000Z");
    void waiting.close();
    const calls: Request[] = [];
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === links.account ? json(accountAnswer({ account: "9" })) : null)], calls);
    expect(await keepClassicPresence({ links, account: ACCOUNT })).toEqual({ confirmed: false, flushed: [] });
    expect(calls.map((call) => call.method)).toEqual(["GET"]);
    expect(waitingPublications(window.localStorage, DEPLOYMENT, ACCOUNT)).toEqual(["8"]);
  });
});

describe("Library presence after an account switch", () => {
  test("a sign-in elsewhere while the account request is in flight confirms nothing", async () => {
    const guard = new AccountGuard(ACCOUNT);
    let cookies = "shelfarr_offline_preview=one";
    globalThis.fetch = routedFetch([
      (request) => {
        if (new URL(request.url).pathname !== links.account) return null;
        cookies = "shelfarr_offline_preview=two";
        return json(accountAnswer());
      },
    ]);
    await downloads.confirmAccount({ base: BASE, account: "9", maxAgeDays: 30 });
    expect(await keepClassicPresence({ links, account: ACCOUNT, active: sessionUnchanged(guard, "shelfarr_offline_preview", () => cookies) })).toEqual({ confirmed: false, flushed: [] });
    expect((await downloads.activeAccount(BASE))?.account).toBe("9");
  });

  test("a locked Library page confirms nothing even when the server still names its account", async () => {
    globalThis.fetch = routedFetch([(request) => (new URL(request.url).pathname === links.account ? json(accountAnswer()) : null)]);
    await downloads.confirmAccount({ base: BASE, account: "9", maxAgeDays: 30 });
    expect(await keepClassicPresence({ links, account: ACCOUNT, active: () => false })).toEqual({ confirmed: false, flushed: [] });
    expect((await downloads.activeAccount(BASE))?.account).toBe("9");
  });
});

describe("the classic account record", () => {
  test("a confirmation whose session changed before its transaction leaves the stored account alone", async () => {
    await downloads.confirmAccount({ base: BASE, account: "9", maxAgeDays: 30 });
    expect(await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30, current: () => false })).toBe(false);
    expect((await downloads.activeAccount(BASE))?.account).toBe("9");
    expect(await downloads.confirmAccount({ base: BASE, account: ACCOUNT, maxAgeDays: 30 })).toBe(true);
    expect((await downloads.activeAccount(BASE))?.account).toBe(ACCOUNT);
  });

  test("the Library treats a rotated preview marker as a session change", () => {
    const guard = new AccountGuard(ACCOUNT);
    let cookies = "shelfarr_offline_preview=one";
    const unchanged = sessionUnchanged(guard, "shelfarr_offline_preview", () => cookies);
    expect(unchanged()).toBe(true);
    cookies = "shelfarr_offline_preview=two";
    expect(unchanged()).toBe(false);
    cookies = "shelfarr_offline_preview=one";
    guard.lock("signed_out");
    expect(unchanged()).toBe(false);
  });
});

describe("offline account marker", () => {
  const continuity = { cookie: COOKIE, deployment: DEPLOYMENT };

  test("downloads open offline only for the account whose marker the browser still carries", () => {
    setCookie(COOKIE, "marker-1");
    rememberMarker(continuity, ACCOUNT, "marker-1", 3600, 1_000, 1_000);
    expect(markerAllows(continuity, ACCOUNT, 2_000)).toBe(true);
    expect(markerAllows(continuity, "9", 2_000)).toBe(false);
    expect(markerAllows(continuity, ACCOUNT, 1_000 + 3601 * 1000)).toBe(false);
    setCookie(COOKIE, "marker-2");
    expect(markerAllows(continuity, ACCOUNT, 2_000)).toBe(false);
  });

  test("a first-visit seed marker counts only while no primary marker exists", () => {
    setCookie(`${COOKIE}_initial`, "seed-1");
    rememberMarker(continuity, ACCOUNT, "seed-1", undefined, Date.now());
    expect(markerAllows(continuity, ACCOUNT)).toBe(true);
    setCookie(COOKIE, "rotated");
    expect(markerAllows(continuity, ACCOUNT)).toBe(false);
  });

  test("a late answer naming an older marker does not replace the visible one", () => {
    setCookie(COOKIE, "marker-2");
    rememberMarker(continuity, ACCOUNT, "marker-2", undefined, Date.now());
    rememberMarker(continuity, "9", "marker-1", undefined, Date.now());
    expect(markerAllows(continuity, ACCOUNT)).toBe(true);
    expect(markerAllows(continuity, "9")).toBe(false);
  });

  test("without a stored marker or cookie the offline pages stay closed", () => {
    expect(markerAllows(continuity, ACCOUNT)).toBe(false);
    setCookie(COOKIE, "marker-1");
    expect(markerAllows(continuity, ACCOUNT)).toBe(false);
  });
});
