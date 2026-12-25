import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import type { Locator, PageEngine, ProgressPlace, ReaderAsset, ReaderPublication, StoredProgress } from "../contract";
import { AudioPlayer } from "../reader/AudioPlayer";
import { EpubReader, type PairedProgress } from "../reader/EpubReader";
import { PageError } from "../reader/shared";
import { isPageFormat, type PageFetcher } from "../reader/pages";
import { PagesReader } from "../reader/PagesReader";
import { LEAVE_WAIT_MS } from "../reader/progress";
import { chosenAsset } from "../reader/ReaderApp";
import { ReaderFrame, type BackTarget } from "../reader/ReaderFrame";
import { classicStatusSaver, ReadingStatus, settleStatus, type StatusHandle } from "../reader/ReadingStatus";
import { useDocumentTitle } from "../title";
import { downloads } from "./classic";
import type { ClassicPublication } from "./contract";
import { DownloadControl } from "./DownloadControl";
import { ClassicProgress } from "./progress";
import { readerPublication } from "./publication";
import { PlaceStatusView } from "./PlaceStatusView";

export type Recovered = { seq: number; progress: StoredProgress | null };

export type ReaderPlace = { account: string; base: string; downloads: string; maxAgeDays: number; current: () => boolean; reloading: () => boolean };

type Props = {
  publication: ClassicPublication;
  raw: unknown;
  place: ReaderPlace;
  online: boolean;
  engine: string;
  pageEngine: PageEngine | undefined;
  back: BackTarget | undefined;
  recovered: Recovered | null;
};

type Opening = { asset: ReaderAsset | null; start: Locator | null; savedElsewhere: boolean };

function storedFrom(place: ProgressPlace, observedAt: string | null, version: number): StoredProgress {
  const now = new Date().toISOString();
  return {
    asset_id: place.asset_id,
    locator: place.locator ?? null,
    position_seconds: typeof place.position_seconds === "number" ? place.position_seconds : null,
    version: Math.max(1, version),
    observed_at: observedAt,
    updated_at: now,
    client_mutation_id: "",
  };
}

export const plainPageFetch: PageFetcher = async (input, init) => {
  const url = new URL(input, window.location.href);
  if (url.origin !== window.location.origin) throw new PageError("Pages must come from this server.");
  const response = await fetch(`${url.pathname}${url.search}`, { ...init, credentials: "same-origin", cache: "no-store", redirect: "manual", referrerPolicy: "no-referrer" });
  if (response.type === "opaqueredirect" || response.status === 401) throw new PageError("Sign in again to keep reading.", "signin");
  return response;
};

function firstOpening(publication: ReaderPublication, restored: StoredProgress | null, requested: string | null): Opening {
  const asked = publication.assets.find((candidate) => candidate.id === requested) ?? null;
  const saved = restored ? publication.assets.find((candidate) => candidate.id === restored.asset_id) ?? null : null;
  const asset = asked ?? saved ?? chosenAsset({ ...publication, progress: null });
  const here = asset !== null && restored?.asset_id === asset.id;
  return { asset, start: here ? (restored?.locator ?? null) : null, savedElsewhere: restored !== null && !here };
}

export type RemoteDecision = { kind: "show" } | { kind: "open"; asset: ReaderAsset } | { kind: "ask" };

export function remoteDecision(publication: ReaderPublication, remote: StoredProgress, session: { moved: boolean; playing: boolean; shown: string | null }): RemoteDecision {
  if (session.moved || session.playing) return { kind: "ask" };
  const target = publication.assets.find((candidate) => candidate.id === remote.asset_id);
  if (!target) return { kind: "ask" };
  if (publication.book_type === "audiobook" || target.id === session.shown) return { kind: "show" };
  return { kind: "open", asset: target };
}

function audioPlaying(): boolean {
  return Array.from(document.querySelectorAll("audio")).some((audio) => !audio.paused);
}

function newer(left: StoredProgress | null, right: StoredProgress | null): StoredProgress | null {
  if (!left) return right;
  if (!right) return left;
  return right.version > left.version ? right : left;
}

function fileAddress(assetId: string): string {
  const url = new URL(window.location.href);
  url.searchParams.set("asset", assetId);
  return `${url.pathname}${url.search}`;
}

export function ReadReader({ publication: classic, raw, place, online, engine, pageEngine, back, recovered }: Props) {
  const publication = useMemo(() => readerPublication(classic), [classic]);
  useDocumentTitle(publication.title);
  const key = downloads.recordKey(downloads.scopeOf(downloads.deploymentOf(place.base), place.account), publication.id);
  const showPlace = useRef<((progress: StoredProgress) => void) | null>(null);
  const moved = useRef(false);
  const leaving = useRef<(() => void | Promise<void>) | null>(null);
  const settling = useRef<(() => void) | null>(null);
  const shownAsset = useRef<string | null>(null);
  const reopen = useRef<((opening: Opening) => void) | null>(null);
  const [accountPlace, setAccountPlace] = useState<StoredProgress | null>(classic.progress ?? null);
  const [progress] = useState(
    () =>
      new ClassicProgress({
        url: classic.progress_url,
        account: place.account,
        base: place.base,
        publication: publication.id,
        saved: publication.progress,
        assets: publication.assets.map((asset) => asset.id),
        confirmed: (confirmed) => {
          setAccountPlace((known) => newer(known, confirmed));
          void downloads.rememberProgress(key, confirmed, classic.reading_status ?? null).catch(() => undefined);
        },
        onRemote: (remote) => {
          const decision = remoteDecision(publication, remote, { moved: moved.current, playing: audioPlaying(), shown: shownAsset.current });
          if (decision.kind === "show" && showPlace.current) {
            showPlace.current(remote);
            return true;
          }
          if (decision.kind === "open" && reopen.current) {
            reopen.current({ asset: decision.asset, start: remote.locator, savedElsewhere: false });
            return true;
          }
          return false;
        },
      }),
  );
  const [restored] = useState(() => {
    const value = progress.restore(publication.progress);
    return value ? storedFrom(value.place, value.observedAt, publication.progress?.version ?? 1) : null;
  });
  const effective = useMemo<ReaderPublication>(() => ({ ...publication, progress: restored }), [publication, restored]);
  const [opening, setOpening] = useState(() => firstOpening(publication, restored, new URLSearchParams(window.location.search).get("asset")));
  reopen.current = setOpening;
  const snapshot = useMemo(() => ({ ...(raw as Record<string, unknown>), progress: accountPlace }), [raw, accountPlace]);
  const status = useSyncExternalStore(progress.subscribe, progress.getStatus, progress.getStatus);

  useEffect(() => {
    if (online && classic.progress) void downloads.rememberProgress(key, classic.progress, classic.reading_status ?? null).catch(() => undefined);
  }, [online, classic, key]);

  useEffect(() => {
    if (!recovered) return;
    const latest = recovered.progress;
    if (latest) {
      setAccountPlace((known) => newer(known, latest));
      void downloads.rememberProgress(key, latest, classic.reading_status ?? null).catch(() => undefined);
    }
    progress.refreshed(latest);
  }, [recovered, progress, key, classic.reading_status]);
  const [remoteNote, setRemoteNote] = useState<string | null>(null);

  useEffect(() => {
    progress.resume();
    if (progress.waiting) progress.flush();
    const leave = () => {
      settling.current?.();
      progress.flush();
    };
    const visibility = () => {
      if (document.visibilityState === "hidden") leave();
      else if (progress.waiting) progress.flush();
    };
    window.addEventListener("pagehide", leave);
    document.addEventListener("visibilitychange", visibility);
    return () => {
      window.removeEventListener("pagehide", leave);
      document.removeEventListener("visibilitychange", visibility);
      progress.stop();
    };
  }, [progress]);

  useEffect(() => {
    const warn = (event: BeforeUnloadEvent) => {
      if (progress.unsaved || (statusSave.current?.unsaved() && !place.reloading())) event.preventDefault();
    };
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [progress, place]);

  const record = useCallback(
    (spot: ProgressPlace, at?: number) => {
      moved.current = true;
      return progress.record(spot, at);
    },
    [progress],
  );
  const flush = useCallback(() => progress.flush(), [progress]);
  const registerPlace = useCallback((show: ((value: StoredProgress) => void) | null) => {
    showPlace.current = show;
  }, []);
  const registerLeave = useCallback((leave: (() => void | Promise<void>) | null) => {
    leaving.current = leave;
  }, []);
  const registerSettle = useCallback((settle: (() => void) | null) => {
    settling.current = settle;
  }, []);
  const statusSave = useRef<StatusHandle | null>(null);
  const registerStatus = useCallback((handle: StatusHandle | null) => {
    statusSave.current = handle;
  }, []);
  const statusAddress = `${place.base}/read/${encodeURIComponent(publication.id)}/reading_status`;
  const saveStatus = useMemo(() => classicStatusSaver(statusAddress, place.account), [statusAddress, place.account]);
  const beforeLeave = useCallback(async () => {
    await Promise.all([leaving.current?.(), progress.drain(LEAVE_WAIT_MS), settleStatus(statusSave.current, LEAVE_WAIT_MS)]);
  }, [progress]);
  const pairedProgress = useCallback<PairedProgress>(
    (audiobook, assets) => {
      const paired = classic.read_along_audiobook;
      return new ClassicProgress({
        url: paired?.progress_url ?? classic.progress_url,
        account: place.account,
        base: place.base,
        publication: audiobook.id,
        saved: audiobook.progress,
        assets: [...assets],
      });
    },
    [classic, place.account, place.base],
  );

  const listening = publication.book_type === "audiobook";
  const asset = listening ? null : opening.asset;
  shownAsset.current = asset?.id ?? null;

  const goToRemote = () => {
    const remote = progress.useRemote();
    if (!remote) return;
    moved.current = false;
    const target = publication.assets.find((candidate) => candidate.id === remote.asset_id);
    if (!target) {
      setRemoteNote("The other device's place is in a file this reader doesn't list any more, so it can't be shown here.");
      return;
    }
    setRemoteNote(null);
    if (listening || target.id === asset?.id) showPlace.current?.(remote);
    else setOpening({ asset: target, start: remote.locator, savedElsewhere: false });
  };

  const body =
    publication.assets.length === 0 ? (
      <div className="state state--empty" role="note">
        <h2>This book can't be opened in this browser</h2>
        <p>Its files are not available on the server right now. Your saved place is kept.</p>
      </div>
    ) : listening ? (
      <AudioPlayer publication={effective} record={record} flush={flush} registerPlace={registerPlace} registerLeave={registerLeave} />
    ) : asset && isPageFormat(asset.format) ? (
      <PagesReader key={asset.id} asset={{ ...asset, format: asset.format }} start={opening.start} savedElsewhere={opening.savedElsewhere} pageEngine={pageEngine} record={record} registerPlace={registerPlace} fetcher={plainPageFetch} />
    ) : asset?.format === "epub" ? (
      <EpubReader
        key={asset.id}
        asset={asset}
        start={opening.start}
        savedElsewhere={opening.savedElsewhere}
        engine={engine}
        record={record}
        registerPlace={registerPlace}
        narration={asset.read_along ? { summary: asset.read_along, audiobook: publication.read_along_audiobook ?? null, observedAt: opening.start ? (restored?.observed_at ?? null) : null } : null}
        flush={flush}
        registerLeave={registerLeave}
        registerSettle={registerSettle}
        pairedProgress={pairedProgress}
      />
    ) : (
      <div className="state state--empty" role="note">
        <h2>This file can't be opened in this browser</h2>
        <p>Choose another file of this book. Your saved place is kept.</p>
      </div>
    );

  const fileChoices =
    !listening && publication.assets.length > 1 ? (
      <details className="reader-menu">
        <summary className="reader-pill">Choose a file</summary>
        <div className="reader-menu-panel">
          <ul className="reader-file-choices">
            {publication.assets.map((file) => (
              <li key={file.id}>
                {file.id === asset?.id ? (
                  <span aria-current="true">{file.filename}</span>
                ) : (
                  <a
                    className="reader-file-choice"
                    href={fileAddress(file.id)}
                    onClick={(event) => {
                      if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
                      event.preventDefault();
                      const href = event.currentTarget.href;
                      void beforeLeave().finally(() => window.location.replace(href));
                    }}
                  >
                    {file.filename}
                    {file.read_along?.status === "available" ? " · Read-along" : ""}
                  </a>
                )}
              </li>
            ))}
          </ul>
        </div>
      </details>
    ) : null;

  const tools = online ? (
    <>
      {fileChoices}
      <ReadingStatus initial={publication.reading_status} save={saveStatus} register={registerStatus} />
      <DownloadControl base={place.base} account={place.account} id={publication.id} publication={snapshot} supported={classic.offline?.supported ?? false} listening={listening} downloadsHref={place.downloads} maxAgeDays={place.maxAgeDays} current={place.current} />
    </>
  ) : (
    <>
      {fileChoices}
      <p className="read-download read-download--opened" data-offline-state="opened">
        Opened from this device
      </p>
    </>
  );

  return (
    <ReaderFrame
      id={publication.id}
      title={publication.title}
      author={publication.author}
      kind={listening ? "Listening" : "Reading"}
      layout={publication.assets.length === 0 ? "plain" : listening ? "listening" : "reading"}
      footer={<PlaceStatusView status={status} onRetry={() => progress.retry()} onKeep={() => progress.keepLocal()} onUseRemote={goToRemote} onDismiss={() => progress.dismissRemote()} />}
      tools={tools}
      beforeLeave={beforeLeave}
      {...(back ? { back } : {})}
    >
      {remoteNote ? (
        <p className="reader-chip reader-notes" role="status">
          {remoteNote}
        </p>
      ) : null}
      {body}
    </ReaderFrame>
  );
}
