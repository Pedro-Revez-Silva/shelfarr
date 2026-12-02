import { cookieValue } from "../offline/store";

const PREFIX = "shelfarr.read.continuity";
const RECHECK_MS = 30_000;
const SEED_SUFFIX = "_initial";
const DENIED = "shelfarr.read.denied";
const KEPT_DENIALS = 16;

type Denial = { marker: string; at: number };

type Marker = { account: string; continuity: string; confirmedAt: number; expiresAt?: number };

export type Continuity = {
  cookie: string | undefined;
  deployment: string;
  storage?: Storage | null;
  cookies?: () => string;
};

function storageOf(continuity: Continuity): Storage | null {
  if (continuity.storage !== undefined) return continuity.storage;
  try {
    return window.localStorage;
  } catch {
    return null;
  }
}

function keyOf(continuity: Continuity): string {
  return `${PREFIX}|${continuity.deployment}`;
}

export function currentMarker(continuity: Continuity): string | null {
  if (!continuity.cookie) return null;
  const cookies = continuity.cookies?.() ?? document.cookie;
  return cookieValue(cookies, continuity.cookie) ?? cookieValue(cookies, `${continuity.cookie}${SEED_SUFFIX}`);
}

function readMarker(continuity: Continuity): Marker | null {
  try {
    const raw = storageOf(continuity)?.getItem(keyOf(continuity));
    const value: unknown = raw ? JSON.parse(raw) : null;
    if (typeof value !== "object" || value === null) return null;
    const marker = value as Partial<Marker>;
    if (typeof marker.account !== "string" || typeof marker.continuity !== "string" || typeof marker.confirmedAt !== "number") return null;
    if (marker.expiresAt !== undefined && typeof marker.expiresAt !== "number") return null;
    return marker as Marker;
  } catch {
    return null;
  }
}

function readDenials(continuity: Continuity): Denial[] {
  try {
    const raw = storageOf(continuity)?.getItem(`${DENIED}|${continuity.deployment}`);
    const value: unknown = raw ? JSON.parse(raw) : [];
    if (!Array.isArray(value)) return [];
    return value.filter((entry): entry is Denial => typeof entry === "object" && entry !== null && typeof entry.marker === "string" && typeof entry.at === "number");
  } catch {
    return [];
  }
}

export function recordDenial(continuity: Continuity, marker: string | null, at: number = Date.now()): void {
  const storage = storageOf(continuity);
  if (!storage) return;
  const entry: Denial = { marker: marker ?? "", at };
  const kept = readDenials(continuity).filter((denial) => denial.marker !== entry.marker || entry.marker === "");
  try {
    storage.setItem(`${DENIED}|${continuity.deployment}`, JSON.stringify([...kept, entry].slice(-KEPT_DENIALS)));
  } catch {
    return;
  }
}

export function isDenied(continuity: Continuity, marker: string | undefined, sentAt: number): boolean {
  return readDenials(continuity).some((denial) => (marker !== undefined && denial.marker !== "" ? denial.marker === marker : sentAt <= denial.at));
}

export function initialDenied(continuity: Continuity): boolean {
  if (!continuity.cookie) return false;
  const cookies = continuity.cookies?.() ?? document.cookie;
  const seedOnly = cookieValue(cookies, continuity.cookie) === null && cookieValue(cookies, `${continuity.cookie}${SEED_SUFFIX}`) !== null;
  return seedOnly && readDenials(continuity).some((denial) => denial.marker === "");
}

export function forgetMarker(continuity: Continuity, confirmedBefore: number): void {
  const storage = storageOf(continuity);
  const stored = readMarker(continuity);
  if (!storage || (stored && stored.confirmedAt >= confirmedBefore)) return;
  try {
    storage.removeItem(keyOf(continuity));
  } catch {
    return;
  }
}

export function rememberMarker(continuity: Continuity, account: string, marker: string | undefined, expiresInSeconds: number | undefined, sentAt: number, now: number = Date.now()): void {
  const storage = storageOf(continuity);
  if (!storage || !continuity.cookie) return;
  try {
    if (!marker || isDenied(continuity, marker, sentAt)) return;
    const visible = currentMarker(continuity);
    if (visible !== null && visible !== marker) return;
    const value: Marker = { account, continuity: marker, confirmedAt: now };
    if (expiresInSeconds !== undefined) value.expiresAt = now + expiresInSeconds * 1000;
    storage.setItem(keyOf(continuity), JSON.stringify(value));
  } catch {
    return;
  }
}

export function markerAllows(continuity: Continuity, account: string, now: number = Date.now()): boolean {
  if (!continuity.cookie) return true;
  const stored = readMarker(continuity);
  const cookie = currentMarker(continuity);
  if (stored === null || cookie === null || stored.account !== account || stored.continuity !== cookie) return false;
  if (isDenied(continuity, stored.continuity, stored.confirmedAt)) return false;
  return stored.expiresAt === undefined || (now <= stored.expiresAt && stored.confirmedAt <= now + 86_400_000);
}

type CookieChange = Event & { changed?: { name: string }[]; deleted?: { name: string }[] };

function currentDenied(continuity: Continuity, marker: string | null, since: number): boolean {
  if (marker === null) return readDenials(continuity).some((denial) => denial.marker === "" && denial.at >= since);
  return readDenials(continuity).some((denial) => denial.marker === marker) || initialDenied(continuity);
}

export function watchMarker(continuity: Continuity, changed: () => void, now: number = Date.now()): () => void {
  if (!continuity.cookie) return () => undefined;
  const name = continuity.cookie;
  const deniedKey = `${DENIED}|${continuity.deployment}`;
  const last = currentMarker(continuity);
  let fired = false;
  const check = () => {
    if (fired) return;
    const marker = currentMarker(continuity);
    if (marker === last && !currentDenied(continuity, marker, now)) return;
    fired = true;
    changed();
  };
  const store = (globalThis as { cookieStore?: EventTarget }).cookieStore;
  const onCookie = (event: Event) => {
    const change = event as CookieChange;
    if ([...(change.changed ?? []), ...(change.deleted ?? [])].some((cookie) => cookie.name === name || cookie.name === `${name}${SEED_SUFFIX}`)) check();
  };
  const onStorage = (event: StorageEvent) => {
    if (event.key === null || event.key === deniedKey) check();
  };
  const onVisible = () => {
    if (document.visibilityState === "visible") check();
  };
  store?.addEventListener("change", onCookie);
  window.addEventListener("storage", onStorage);
  window.addEventListener("focus", check);
  window.addEventListener("pageshow", check);
  document.addEventListener("visibilitychange", onVisible);
  const timer = setInterval(check, RECHECK_MS);
  check();
  return () => {
    store?.removeEventListener("change", onCookie);
    window.removeEventListener("storage", onStorage);
    window.removeEventListener("focus", check);
    window.removeEventListener("pageshow", check);
    document.removeEventListener("visibilitychange", onVisible);
    clearInterval(timer);
  };
}
