import { useCallback, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { AccountGuard } from "../api/account-guard";
import { LockedScreen } from "../components/LockedScreen";
import { databaseNameFor } from "../offline/store";
import type { StoredProgress } from "../contract";
import type { BackTarget } from "../reader/ReaderFrame";
import { createServices, ServicesProvider, useGuardState, type Services } from "../services";
import { useDocumentTitle } from "../title";
import { downloads, type ActiveAccount } from "./classic";
import type { ClassicAccount, ClassicPublication, ReadBoot } from "./contract";
import { forgetMarker, markerAllows, rememberMarker, watchMarker, type Continuity } from "./continuity";
import { parseClassicPublication, UnreadablePublication } from "./publication";
import { ReadDownloads } from "./ReadDownloads";
import { ReadReader, type Recovered } from "./ReadReader";
import { fetchReaderPublication, setCsrfToken } from "./server";
import { echoIsCurrent, grantable, verifiedAccount, type VerifiedAnswer } from "./verify";
import "./read.css";

export type ReadRoute = { kind: "reader"; id: string } | { kind: "downloads" } | { kind: "home" };

export function readRoute(pathname: string, base: string): ReadRoute {
  const path = pathname.startsWith(`${base}/`) ? pathname.slice(base.length) : pathname;
  const reader = /^\/read\/([1-9]\d{0,18})\/?$/.exec(path);
  if (reader?.[1]) return { kind: "reader", id: reader[1] };
  if (/^\/read\/downloads\/?$/.test(path)) return { kind: "downloads" };
  return { kind: "home" };
}

type Connection = { kind: "online"; account: ClassicAccount } | { kind: "offline"; active: ActiveAccount; connected: "no" | "yes" | "signed_out" };

type State =
  | { kind: "loading" }
  | { kind: "ready"; connection: Connection }
  | { kind: "signed_out"; heading: string; message: string; online: boolean }
  | { kind: "unavailable"; message: string };

const RECONNECT_FIRST_MS = 1500;
const RECONNECT_MS = 30_000;
const DAY_MS = 86_400_000;

function continuityOf(boot: ReadBoot): Continuity {
  return { cookie: boot.continuity_cookie, deployment: downloads.deploymentOf(boot.base) };
}

function lapsed(active: ActiveAccount, now: number): boolean {
  return now > active.confirmedAt + active.maxAgeDays * DAY_MS || active.confirmedAt > now + DAY_MS;
}

async function confirmOnline(boot: ReadBoot, account: ClassicAccount, sentAt: number): Promise<boolean> {
  const continuity = continuityOf(boot);
  const current = () => echoIsCurrent(continuity, account) && grantable(continuity, account, sentAt);
  if (!current()) return false;
  setCsrfToken(document, account.csrf_token);
  rememberMarker(continuity, account.account, account.continuity, account.offline_expires_in, sentAt);
  if (!downloads.support().ok || !(await downloads.hasWorker(boot.base))) return true;
  if (!current()) return false;
  return downloads.confirmAccount({ base: boot.base, account: account.account, maxAgeDays: account.session_max_age_days, current });
}

async function forgetAccount(boot: ReadBoot, askedAt: number): Promise<void> {
  forgetMarker(continuityOf(boot), askedAt);
  if (downloads.support().ok && (await downloads.hasWorker(boot.base))) await downloads.clearAccount(boot.base, askedAt);
}

async function offlineState(boot: ReadBoot): Promise<State> {
  const check = downloads.support();
  if (!check.ok) return { kind: "unavailable", message: "Shelfarr can't be reached, and this browser can't keep books for offline use." };
  const active = await downloads.activeAccount(boot.base).catch(() => null);
  if (!active) return { kind: "signed_out", heading: "Sign in to use downloads", message: "Downloads open only for the account that saved them on this browser. Connect to the internet and sign in.", online: false };
  if (active.expired || lapsed(active, Date.now()) || !markerAllows(continuityOf(boot), active.account)) {
    return { kind: "signed_out", heading: "Sign in again", message: "It has been a while since this browser confirmed your account, or the account changed. Connect to the internet and sign in to keep using your downloads.", online: false };
  }
  return { kind: "ready", connection: { kind: "offline", active, connected: "no" } };
}

export function ReadApp({ boot }: { boot: ReadBoot }) {
  const [state, setState] = useState<State>({ kind: "loading" });
  const route = useMemo(() => readRoute(window.location.pathname, boot.base), [boot.base]);

  const load = useCallback(async () => {
    setState({ kind: "loading" });
    const askedAt = Date.now();
    const answer = await verifiedAccount(boot, continuityOf(boot));
    if (answer.kind === "account") {
      const current = await confirmOnline(boot, answer.account, answer.sentAt).catch(() => false);
      if (!current) return window.location.reload();
      setState({ kind: "ready", connection: { kind: "online", account: answer.account } });
    } else if (answer.kind === "signed_out") {
      await forgetAccount(boot, askedAt).catch(() => undefined);
      setState({ kind: "signed_out", heading: "Sign in to Shelfarr", message: "Your session ended. Sign in to open your books; places saved on this device are kept.", online: true });
    } else if (answer.kind === "unreachable") {
      setState(await offlineState(boot));
    } else if (answer.kind === "stale") {
      setState({ kind: "unavailable", message: "The signed-in account changed while this page was opening. Try again to continue as the current account." });
    } else {
      setState({ kind: "unavailable", message: "The server answered with something this page doesn't understand. Reload the page to try again." });
    }
  }, [boot]);

  useEffect(() => {
    void load();
  }, [load]);

  switch (state.kind) {
    case "loading":
      return (
        <p className="boot-message" role="status">
          Opening Shelfarr…
        </p>
      );
    case "unavailable":
      return <Notice heading="Shelfarr is unavailable here" message={state.message} action={<button type="button" className="button button--primary" onClick={() => void load()}>Try again</button>} />;
    case "signed_out":
      return (
        <Notice
          heading={state.heading}
          message={state.message}
          action={
            <a className="button button--primary" href={state.online && route.kind !== "home" ? window.location.href : boot.sign_in}>
              Sign in
            </a>
          }
        />
      );
    case "ready":
      return <Signed boot={boot} route={route} initial={state.connection} />;
  }
}

function Notice({ heading, message, action }: { heading: string; message: string; action: ReactNode }) {
  useDocumentTitle(heading);
  return (
    <main id="main" className="downloads read-notice" aria-labelledby="read-notice-heading">
      <h1 id="read-notice-heading">{heading}</h1>
      <p role="status">{message}</p>
      <p className="state-actions">{action}</p>
    </main>
  );
}

function accountOf(connection: Connection): string {
  return connection.kind === "online" ? connection.account.account : connection.active.account;
}

function usePreviewSaves(boot: ReadBoot): string | null {
  const [exists, setExists] = useState(false);
  useEffect(() => {
    let current = true;
    void previewSavesExist(boot.mount).then((found) => {
      if (current) setExists(found);
    });
    return () => {
      current = false;
    };
  }, [boot.mount]);
  return exists ? boot.preview_downloads : null;
}

function lockFor(answer: VerifiedAnswer, account: string): "signed_out" | "account_changed" | null {
  if (answer.kind === "signed_out") return "signed_out";
  if (answer.kind === "account" && answer.account.account !== account) return "account_changed";
  return null;
}

function Signed({ boot, route, initial }: { boot: ReadBoot; route: ReadRoute; initial: Connection }) {
  const account = accountOf(initial);
  const previewDownloads = usePreviewSaves(boot);
  const [connection, setConnection] = useState(initial);
  const [recovery, setRecovery] = useState<Recovery | null>(null);
  const [degraded, setDegraded] = useState(false);
  const reachable = (connection.kind === "online" || connection.connected === "yes") && !degraded;
  const disconnected = (connection.kind === "offline" && connection.connected !== "yes") || degraded;
  const checking = useRef<Promise<void> | null>(null);
  const reloading = useRef(false);
  const reload = useCallback(() => {
    reloading.current = true;
    window.addEventListener(
      "beforeunload",
      () => {
        setTimeout(() => {
          reloading.current = false;
        }, 0);
      },
      { once: true },
    );
    window.location.reload();
  }, []);
  const [services] = useState<Services>(() => {
    const guard = new AccountGuard(account);
    const created = createServices({ boot: { version: 1, account, mount: boot.mount, api: boot.api, classic_library: boot.library }, guard, csrfToken: () => document.querySelector<HTMLMetaElement>('meta[name="csrf-token"]')?.content || null });
    const revalidate = () => {
      if (!guard.isActive() || checking.current || !online.current) return;
      checking.current = (async () => {
        const askedAt = Date.now();
        const answer = await verifiedAccount(boot, continuityOf(boot));
        const lock = lockFor(answer, account);
        if (lock === "signed_out") await forgetAccount(boot, askedAt).catch(() => undefined);
        if (lock) return guard.lock(lock, askedAt);
        if (answer.kind === "account" && !(await confirmOnline(boot, answer.account, answer.sentAt).catch(() => false))) reload();
      })().finally(() => {
        checking.current = null;
      });
    };
    return { ...created, revalidate };
  });
  const online = useRef(reachable);
  online.current = reachable;

  useEffect(() => watchMarker(continuityOf(boot), reload), [boot, reload]);

  useEffect(() => {
    if (!reachable) return;
    const check = () => services.revalidate();
    const visible = () => {
      if (document.visibilityState === "visible") check();
    };
    window.addEventListener("focus", check);
    window.addEventListener("pageshow", check);
    document.addEventListener("visibilitychange", visible);
    return () => {
      window.removeEventListener("focus", check);
      window.removeEventListener("pageshow", check);
      document.removeEventListener("visibilitychange", visible);
    };
  }, [reachable, services]);

  useEffect(() => {
    if (!disconnected) return;
    let stopped = false;
    let timer: ReturnType<typeof setTimeout> | null = null;
    const reconnect = async () => {
      if (timer) clearTimeout(timer);
      const askedAt = Date.now();
      const answer = await verifiedAccount(boot, continuityOf(boot));
      if (stopped) return;
      if (answer.kind === "account") {
        if (answer.account.account !== account) return reload();
        const current = await confirmOnline(boot, answer.account, answer.sentAt).catch(() => false);
        if (stopped) return;
        if (!current) return reload();
        const latest = route.kind === "reader" ? await fetchReaderPublication(boot, route.id) : null;
        if (stopped) return;
        if (latest && (latest.kind !== "publications" || latest.account !== account)) {
          timer = setTimeout(() => void reconnect(), RECONNECT_MS);
          return;
        }
        if (connection.kind === "offline") setConnection({ ...connection, connected: "yes" });
        setDegraded(false);
        if (latest?.kind === "publications" && route.kind === "reader") setRecovery((previous) => ({ seq: (previous?.seq ?? 0) + 1, raw: publicationIn(latest.publications, route.id) }));
        return;
      }
      if (answer.kind === "signed_out") {
        await forgetAccount(boot, askedAt).catch(() => undefined);
        if (stopped) return;
        services.guard.lock("signed_out", askedAt);
        if (connection.kind === "offline") setConnection({ ...connection, connected: "signed_out" });
        return;
      }
      timer = setTimeout(() => void reconnect(), RECONNECT_MS);
    };
    const backOnline = () => void reconnect();
    const expire = () => {
      if (connection.kind === "offline" && (lapsed(connection.active, Date.now()) || !markerAllows(continuityOf(boot), account))) reload();
    };
    timer = setTimeout(() => void reconnect(), RECONNECT_FIRST_MS);
    window.addEventListener("online", backOnline);
    window.addEventListener("pageshow", expire);
    window.addEventListener("focus", expire);
    return () => {
      stopped = true;
      if (timer) clearTimeout(timer);
      window.removeEventListener("online", backOnline);
      window.removeEventListener("pageshow", expire);
      window.removeEventListener("focus", expire);
    };
  }, [boot, connection, account, disconnected, services, route, reload]);

  const current = useCallback(() => services.guard.isActive() && markerAllows(continuityOf(boot), account), [services, boot, account]);
  const forcingReload = useCallback(() => reloading.current, []);

  const banner =
    degraded ? (
      <p className="notice offline-reconnected read-offline" role="status">
        Shelfarr can't be reached right now. Downloaded books open from this device, and your places sync when it's back.
      </p>
    ) : connection.kind === "offline" ? (
      connection.connected === "yes" ? (
        <p className="notice offline-reconnected" role="status">
          You're back online. <a href={boot.library}>Open your full library</a>
        </p>
      ) : connection.connected === "signed_out" ? (
        <p className="notice offline-reconnected" role="status">
          You're online, but signed out. Sign in to sync your place; it is kept on this device. <a href={boot.sign_in}>Sign in</a>
        </p>
      ) : (
        <p className="notice offline-reconnected read-offline" role="status">
          You're offline. Downloaded books open without a connection, and your places sync when you're back.
        </p>
      )
    ) : null;

  return (
    <ServicesProvider services={services}>
      <Guarded boot={boot}>
        <a className="skip-link" href="#main">
          Skip to content
        </a>
        {banner}
        {route.kind === "reader" ? (
          <ReaderRoute boot={boot} id={route.id} connection={connection} recovery={recovery} current={current} reloading={forcingReload} onUnreachable={() => setDegraded(true)} />
        ) : (
          <ReadDownloads
            base={boot.base}
            account={account}
            connected={reachable}
            publications={boot.publications}
            library={reachable ? boot.library : null}
            previewDownloads={previewDownloads}
          />
        )}
      </Guarded>
    </ServicesProvider>
  );
}

function Guarded({ boot, children }: { boot: ReadBoot; children: ReactNode }) {
  const guard = useGuardState();
  if (guard.status !== "active") return <LockedScreen reason={guard.status} classicLibrary={boot.library} />;
  return <>{children}</>;
}

type Loaded = { kind: "loading" } | { kind: "open"; publication: ClassicPublication; raw: unknown; online: boolean } | { kind: "missing"; offline: boolean } | { kind: "failed"; message: string };

function offlineBack(boot: ReadBoot): BackTarget {
  return { href: boot.downloads, label: "Your downloads", returns: false };
}

async function savedEdition(boot: ReadBoot, account: string, id: string): Promise<Loaded> {
  const key = downloads.recordKey(downloads.scopeOf(downloads.deploymentOf(boot.base), account), id);
  const record = await downloads.getRecord(key).catch(() => undefined);
  if (!record?.publication) return { kind: "missing", offline: true };
  const usable = await downloads.verify(record).catch(() => false);
  if (!usable) {
    await downloads.markEvicted(record).catch(() => undefined);
    return { kind: "missing", offline: true };
  }
  if (!markerAllows(continuityOf(boot), account)) return { kind: "failed", message: "Sign in again to open your downloads." };
  try {
    return { kind: "open", publication: parseClassicPublication(record.publication), raw: record.publication, online: false };
  } catch (error) {
    return { kind: "failed", message: error instanceof UnreadablePublication ? error.message : "This download can't be opened." };
  }
}

type Recovery = { seq: number; raw: unknown };

type RouteProps = { boot: ReadBoot; id: string; connection: Connection; recovery: Recovery | null; current: () => boolean; reloading: () => boolean; onUnreachable: () => void };

function ReaderRoute({ boot, id, connection, recovery, current, reloading, onUnreachable }: RouteProps) {
  const [unreachable] = useState(() => onUnreachable);
  const account = accountOf(connection);
  const [loaded, setLoaded] = useState<Loaded>({ kind: "loading" });
  const started = useRef(false);

  useEffect(() => {
    if (started.current) return;
    started.current = true;
    void (async () => {
      if (connection.kind === "offline") return setLoaded(await savedEdition(boot, account, id));
      const answer = await fetchReaderPublication(boot, id);
      if (answer.kind === "unreachable") {
        unreachable();
        return setLoaded(await savedEdition(boot, account, id));
      }
      if (answer.kind === "signed_out") return window.location.reload();
      if (answer.kind !== "publications" || answer.account !== account) return setLoaded({ kind: "failed", message: "This book could not be opened. Reload the page to try again." });
      setLoaded(openedFrom(publicationIn(answer.publications, id)));
    })();
  }, [boot, account, id, connection.kind, unreachable]);

  const opened = loaded.kind === "open";
  useEffect(() => {
    if (recovery && !opened) setLoaded(openedFrom(recovery.raw));
  }, [recovery, opened]);
  const recovered = useMemo<Recovered | null>(() => (recovery ? { seq: recovery.seq, progress: progressIn(recovery.raw) } : null), [recovery]);

  useDocumentTitle(loaded.kind === "loading" ? "Opening book" : loaded.kind === "open" ? loaded.publication.title : "Book unavailable");

  if (loaded.kind === "loading") {
    return (
      <p className="boot-message" role="status">
        Opening your book…
      </p>
    );
  }
  if (loaded.kind === "missing" || loaded.kind === "failed") {
    const message = loaded.kind === "failed" ? loaded.message : loaded.offline ? "This book isn't available on this device. Downloads that are ready are listed below." : "This book is no longer in your library.";
    if (loaded.kind === "missing" && loaded.offline) {
      return <ReadDownloads base={boot.base} account={account} connected={false} publications={boot.publications} library={null} previewDownloads={null} notice={message} />;
    }
    return <Notice heading="This book could not be opened" message={message} action={<a className="button" href={boot.library}>Back to your library</a>} />;
  }
  const maxAgeDays = connection.kind === "online" ? connection.account.session_max_age_days : connection.active.maxAgeDays;
  return (
    <ReadReader
      publication={loaded.publication}
      raw={loaded.raw}
      place={{ account, base: boot.base, downloads: boot.downloads, maxAgeDays, current, reloading }}
      online={loaded.online}
      engine={boot.reader_engine}
      pageEngine={boot.page_engine}
      back={loaded.online ? undefined : offlineBack(boot)}
      recovered={recovered}
    />
  );
}

function publicationIn(publications: unknown[], id: string): unknown {
  return publications.find((item) => typeof item === "object" && item !== null && String((item as { id?: unknown }).id) === id) ?? null;
}

function openedFrom(raw: unknown): Loaded {
  if (!raw) return { kind: "missing", offline: false };
  try {
    return { kind: "open", publication: parseClassicPublication(raw), raw, online: true };
  } catch (error) {
    return { kind: "failed", message: error instanceof UnreadablePublication ? error.message : "This book could not be opened." };
  }
}

function progressIn(raw: unknown): StoredProgress | null {
  if (!raw) return null;
  try {
    return parseClassicPublication(raw).progress ?? null;
  } catch {
    return null;
  }
}

export async function previewSavesExist(mount: string, factory: IDBFactory | undefined = globalThis.indexedDB): Promise<boolean> {
  if (!factory || typeof factory.databases !== "function") return false;
  const name = databaseNameFor(mount, "rails");
  return (await factory.databases().catch(() => [])).some((database) => database.name === name);
}
