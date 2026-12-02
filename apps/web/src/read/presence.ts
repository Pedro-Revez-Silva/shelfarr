import { useEffect } from "react";
import type { AccountGuard } from "../api/account-guard";
import type { ReadLinks, StoredProgress } from "../contract";
import { cookieValue } from "../offline/store";
import { ConsumerProgressSync, downloads } from "./classic";
import { isDenied, rememberMarker } from "./continuity";
import { parseClassicPublication } from "./publication";
import { fetchAccount, fetchPublications, MAX_PUBLICATIONS } from "./server";

const OUTBOX_PREFIX = "shelfarr.progress.v1";
const PUBLICATION = /^[1-9]\d{0,18}$/;

export function waitingPublications(storage: Storage, deployment: string, account: string): string[] {
  const prefix = `${[OUTBOX_PREFIX, deployment, account].map(encodeURIComponent).join("|")}|`;
  const found = new Set<string>();
  for (let index = 0; index < storage.length; index++) {
    const key = storage.key(index);
    if (!key?.startsWith(prefix)) continue;
    const id = decodeURIComponent(key.slice(prefix.length).split("|")[0] ?? "");
    if (PUBLICATION.test(id)) found.add(id);
  }
  return [...found];
}

function localStorageOrNull(): Storage | null {
  try {
    return window.localStorage;
  } catch {
    return null;
  }
}

export type PresenceResult = { confirmed: boolean; flushed: string[] };

type PresenceOptions = { links: ReadLinks; account: string; active?: () => boolean; storage?: Storage | null; fetcher?: typeof fetch };

const NOTHING: PresenceResult = { confirmed: false, flushed: [] };

export async function keepClassicPresence({ links, account, active = () => true, storage = localStorageOrNull(), fetcher = fetch }: PresenceOptions): Promise<PresenceResult> {
  const answer = await fetchAccount(links, fetcher);
  if (answer.kind !== "account" || answer.account.account !== account) return NOTHING;
  const deployment = downloads.deploymentOf(links.base);
  const continuity = { cookie: links.continuity_cookie, deployment, storage };
  const { continuity: marker, offline_expires_in: expiresIn, session_max_age_days: maxAgeDays } = answer.account;
  const granted = () => active() && !isDenied(continuity, marker, answer.sentAt);
  if (!granted()) return NOTHING;
  rememberMarker(continuity, account, marker, expiresIn, answer.sentAt);
  if (downloads.support().ok && (await downloads.hasWorker(links.base))) {
    if (!granted()) return NOTHING;
    const confirmed = await downloads.confirmAccount({ base: links.base, account, maxAgeDays, current: granted }).catch(() => false);
    if (!confirmed) return NOTHING;
  }
  if (!active()) return { confirmed: true, flushed: [] };
  return { confirmed: true, flushed: storage ? await flushWaiting(links, account, deployment, storage, fetcher, active) : [] };
}

async function flushWaiting(links: ReadLinks, account: string, deployment: string, storage: Storage, fetcher: typeof fetch, active: () => boolean): Promise<string[]> {
  const ids = waitingPublications(storage, deployment, account);
  const flushed: string[] = [];
  for (let start = 0; start < ids.length; start += MAX_PUBLICATIONS) {
    const answer = await fetchPublications(links, ids.slice(start, start + MAX_PUBLICATIONS), fetcher);
    if (answer.kind !== "publications" || answer.account !== account) return flushed;
    for (const raw of answer.publications) {
      if (!active()) return flushed;
      let publication;
      try {
        publication = parseClassicPublication(raw);
      } catch {
        continue;
      }
      const key = downloads.recordKey(downloads.scopeOf(deployment, account), publication.id);
      const sync = new ConsumerProgressSync<StoredProgress>({
        url: publication.progress_url,
        account,
        base: links.base,
        publication: publication.id,
        version: publication.progress?.version ?? 0,
        assets: publication.assets.map((asset) => asset.id),
        storage,
        onServerProgress: (progress) => void downloads.rememberProgress(key, progress, publication.reading_status ?? null).catch(() => undefined),
      });
      if (sync.waiting && !sync.blocked) flushed.push(publication.id);
      await sync.close();
    }
  }
  return flushed;
}

export function sessionUnchanged(guard: AccountGuard, marker: string | undefined, cookies: () => string = () => document.cookie): () => boolean {
  const initial = marker ? cookieValue(cookies(), marker) : null;
  return () => guard.isActive() && (!marker || cookieValue(cookies(), marker) === initial);
}

export function ClassicPresence({ links, guard, marker }: { links: ReadLinks | undefined; guard: AccountGuard; marker: string | undefined }): null {
  useEffect(() => {
    if (!links) return;
    void keepClassicPresence({ links, account: guard.account, active: sessionUnchanged(guard, marker) }).catch(() => undefined);
  }, [links, guard, marker]);
  return null;
}
