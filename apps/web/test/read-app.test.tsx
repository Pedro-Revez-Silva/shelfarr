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
    expect(within(control).getByRole("link", { name: "Manage downloads" }).getAttribute("href")).toBe(`${BASE}/read/downloads`);
    const record = await downloads.getRecord(KEY);
    expect(record?.publication?.assets.map((asset) => asset.id)).toEqual([TRACK]);
    expect(environment.caches.stores.get(MEDIA)?.entries.has(`http://shelf.test${BASE}/read/8/assets/${TRACK}`)).toBe(true);
    expect((await downloads.activeAccount(BASE))?.account).toBe(ACCOUNT);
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
    expect(screen.getByRole("link", { name: /Your downloads/ }).getAttribute("href")).toBe(`${BASE}/read/downloads`);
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
  test("a signed-out page whose account check rotates the marker stays on the sign-in screen", async () => {
    const reload = spyOn(window.location, "reload").mockImplementation(() => undefined);
    let rotation = 0;
    globalThis.fetch = routedFetch([
      (request) => {
        if (new URL(request.url).pathname !== readBoot.account) return null;
        setCookie(COOKIE, `refused-${++rotation}`);
        return json({ error: "signed_out" }, 401);
      },
    ]);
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
