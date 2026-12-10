import { IDBFactory } from "fake-indexeddb";
import { nativeWeb } from "./setup";
import type { ReadBoot } from "../src/read/contract";

export const BASE = "/sub";
export const ACCOUNT = "7";
export const ORIGIN = "http://shelf.test";
export const DEPLOYMENT = `${ORIGIN}${BASE}`;
export const COOKIE = "shelfarr_offline_read";
export const TRACK = "a".repeat(64);

export const readBoot: ReadBoot = {
  version: 1,
  runtime: "read",
  base: BASE,
  library: `${BASE}/read`,
  downloads: `${BASE}/read/downloads`,
  account: `${BASE}/read/offline/account`,
  publications: `${BASE}/read/offline/publications`,
  sign_in: `${BASE}/session/new`,
  mount: `${BASE}/preview`,
  api: `${BASE}/preview/api/v1`,
  preview_downloads: `${BASE}/preview/read/downloads`,
  reader_engine: `${BASE}/assets/consumer_reader_engine-0123.js`,
  continuity_cookie: COOKIE,
};

export function audiobook(overrides: Record<string, unknown> = {}) {
  return {
    id: "8",
    title: "A Listening Life",
    author: "Ada Voice",
    description: "",
    book_type: "audiobook",
    content_kind: "book",
    cover_url: null,
    cover_style: "stone",
    reading_status: "unread",
    progress: null,
    progress_url: `${BASE}/read/8/progress`,
    progress_scope: { account: ACCOUNT, base: BASE },
    offline: { supported: true },
    assets: [{ id: TRACK, filename: "Part 1.mp3", format: "mp3", media_type: "audio/mpeg", size_bytes: 6, position: 0, content_url: `${BASE}/read/8/assets/${TRACK}` }],
    ...overrides,
  };
}

type Stored = { body: Blob; headers: Headers; status: number };

export class MemoryCache {
  readonly entries = new Map<string, Stored>();
  async keys() {
    return [...this.entries.keys()].map((url) => new Request(url));
  }
  async put(url: string, response: Response) {
    const body = await response.blob();
    this.entries.set(new URL(url, ORIGIN).href, { body, headers: new Headers(response.headers), status: response.status });
  }
  async delete(url: string) {
    return this.entries.delete(new URL(url, ORIGIN).href);
  }
  async match(url: string) {
    const stored = this.entries.get(new URL(url, ORIGIN).href);
    return stored ? new Response(stored.body, { status: stored.status, headers: stored.headers }) : undefined;
  }
}

export class MemoryCaches {
  readonly stores = new Map<string, MemoryCache>();
  async keys() {
    return [...this.stores.keys()];
  }
  async has(name: string) {
    return this.stores.has(name);
  }
  async open(name: string) {
    if (!this.stores.has(name)) this.stores.set(name, new MemoryCache());
    return this.stores.get(name) as MemoryCache;
  }
  async delete(name: string) {
    return this.stores.delete(name);
  }
}

export type Environment = { caches: MemoryCaches; registered: () => boolean; restore: () => void };

export function installClassicEnvironment({ worker = false }: { worker?: boolean } = {}): Environment {
  const caches = new MemoryCaches();
  const factory = new IDBFactory();
  let registered = worker;
  const registration = () => ({ scope: `${DEPLOYMENT}/read`, active: { state: "activated" }, installing: null, waiting: null, unregister: async () => true });
  if (worker) void caches.open(`shelfarr-offline-shell.v1|${DEPLOYMENT}|test`);
  const serviceWorker = {
    getRegistration: async () => (registered ? registration() : undefined),
    register: async () => {
      registered = true;
      await caches.open(`shelfarr-offline-shell.v1|${DEPLOYMENT}|test`);
      return registration();
    },
  };
  const targets: [object, string, unknown][] = [
    [window, "isSecureContext", true],
    [globalThis, "isSecureContext", true],
    [navigator, "serviceWorker", serviceWorker],
    [globalThis, "caches", caches],
    [window, "caches", caches],
    [globalThis, "indexedDB", factory],
    [window, "indexedDB", factory],
    [globalThis, "TransformStream", nativeWeb.TransformStream],
    [globalThis, "ReadableStream", nativeWeb.ReadableStream],
    [globalThis, "AbortController", nativeWeb.AbortController],
    [globalThis, "AbortSignal", nativeWeb.AbortSignal],
  ];
  const saved = targets.map(([target, key]) => Object.getOwnPropertyDescriptor(target, key));
  for (const [target, key, value] of targets) Object.defineProperty(target, key, { value, configurable: true, writable: true });
  return {
    caches,
    registered: () => registered,
    restore: () =>
      targets.forEach(([target, key], index) => {
        const previous = saved[index];
        if (previous) Object.defineProperty(target, key, previous);
        else delete (target as Record<string, unknown>)[key];
      }),
  };
}

export type Route = (request: Request) => Response | Promise<Response> | null;

export function routedFetch(routes: Route[], calls: Request[] = []): typeof fetch {
  return (async (input: RequestInfo | URL, init?: RequestInit) => {
    const request = new Request(new URL(typeof input === "string" ? input : input instanceof URL ? input.href : input.url, ORIGIN), init);
    calls.push(request.clone());
    for (const route of routes) {
      const answer = await route(request);
      if (answer) return answer;
    }
    throw new TypeError("Failed to fetch");
  }) as typeof fetch;
}

export function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

export function accountAnswer(overrides: Record<string, unknown> = {}) {
  return { account: ACCOUNT, csrf_token: "fresh-token", session_max_age_days: 30, continuity: "marker-1", offline_expires_in: 86_400, ...overrides };
}

export function setCookie(name: string, value: string | null): void {
  document.cookie = value === null ? `${name}=; expires=Thu, 01 Jan 1970 00:00:00 GMT; path=/` : `${name}=${value}; path=/`;
}
