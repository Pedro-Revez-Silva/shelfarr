import { describe, expect, test } from "bun:test";
import { AccountGuard } from "../src/api/account-guard";
import { ApiClient, type ProgressAnswer } from "../src/api/client";
import { ApiError } from "../src/api/errors";
import type { ProgressRequest, StoredProgress } from "../src/contract";
import { readerEnvelopeSchema } from "../src/contract";
import { AudioSession } from "../src/reader/audio";
import { bookRemaining, chapterAt, parseClock, segmentAt, trackChapters } from "../src/reader/chapters";
import { loadEngine, type ReaderEngine } from "../src/reader/engine";
import { applyTypographyStyle, EpubSession, keepImageShapes, themeRules, typographyCss } from "../src/reader/epub";
import { NarrationSession } from "../src/reader/narration";
import { readAlong } from "../src/reader/shared";
import { pageKey, playKey } from "../src/reader/keys";
import { goReaderLink, goSummaryReaderLink, readerPublicationId } from "../src/reader/links";
import { ProgressSession, type SaveState } from "../src/reader/progress";
import { backTarget } from "../src/reader/ReaderFrame";
import { ACCOUNT, boot, deferred, detail, FakeServer, summary } from "./helpers";

const ASSET = "a".repeat(64);
const OTHER = "b".repeat(64);
const NOW = Date.parse("2026-11-15T12:00:00.000Z");
const place = (progression: number) => ({ asset_id: ASSET, locator: { href: "OEBPS/one.xhtml", type: "application/xhtml+xml", locations: { progression, cfi: `epubcfi(/6/2!/4/${progression})` } } });

function stored(overrides: Partial<StoredProgress> = {}): StoredProgress {
  return { asset_id: ASSET, locator: place(0.1).locator, position_seconds: null, version: 1, observed_at: "2026-11-15T11:00:00.000Z", updated_at: "2026-11-15T11:00:01.000Z", client_mutation_id: "server-1", ...overrides };
}

type Call = { body: ProgressRequest; keepalive: boolean };

function harness(answers: ((body: ProgressRequest) => Promise<ProgressAnswer>)[], saved: StoredProgress | null = null) {
  const guard = new AccountGuard(ACCOUNT);
  const calls: Call[] = [];
  const confirmed: StoredProgress[] = [];
  let clock = NOW;
  let id = 0;
  const session = new ProgressSession({
    write: (body, options) => {
      calls.push({ body, keepalive: options.keepalive });
      const next = answers.shift();
      if (!next) throw new Error("unexpected write");
      return next(body);
    },
    guard,
    assets: new Set([ASSET]),
    saved,
    confirmed: (progress) => confirmed.push(progress),
    now: () => clock,
    uuid: () => `mutation-${++id}`,
    delayMs: 5,
  });
  const states: SaveState["kind"][] = [];
  session.subscribe(() => states.push(session.getState().kind));
  return { guard, calls, session, states, confirmed, tick: (ms: number) => (clock += ms) };
}

const savedAnswer = (version: number) => async (body: ProgressRequest): Promise<ProgressAnswer> => ({ kind: "saved", progress: stored({ ...body, locator: body.locator ?? null, version, client_mutation_id: body.client_mutation_id, observed_at: body.observed_at }) });
const settle = () => new Promise((resolve) => setTimeout(resolve, 25));

describe("saving a reading place", () => {
  test("a deliberate move is sent once, after a short wait, with the time of the move and the known version", async () => {
    const { calls, session, states, confirmed, tick } = harness([savedAnswer(4)], stored({ version: 3 }));
    session.record(place(0.2));
    tick(1000);
    session.record(place(0.3));
    tick(700);
    await settle();
    expect(calls).toEqual([{ body: { ...place(0.3), observed_at: "2026-11-15T12:00:01.000Z", expected_version: 3, client_mutation_id: "mutation-1" }, keepalive: false }]);
    expect(states).toEqual(["saving", "saved"]);
    expect(confirmed.map((progress) => [progress.version, progress.locator])).toEqual([[4, place(0.3).locator]]);
  });

  test("an uncertain answer is never resent by itself; Retry sends the identical request and later places follow it", async () => {
    const failure = async (): Promise<ProgressAnswer> => {
      throw new ApiError("network", "lost");
    };
    const { calls, session, tick } = harness([failure, savedAnswer(1), savedAnswer(2)]);
    session.record(place(0.2));
    await settle();
    expect(session.getState().kind).toBe("uncertain");
    tick(5000);
    session.record(place(0.4));
    await settle();
    expect(calls).toHaveLength(1);
    session.retry();
    await settle();
    await settle();
    expect(calls[1]?.body).toEqual(calls[0]?.body as ProgressRequest);
    expect(calls[2]?.body).toEqual({ ...place(0.4), observed_at: "2026-11-15T12:00:05.000Z", expected_version: 1, client_mutation_id: "mutation-2" });
    expect(session.getState().kind).toBe("saved");
  });

  test("a refused token waits for Retry and resends the same mutation; a rejected place is reported and dropped", async () => {
    const csrf = async (): Promise<ProgressAnswer> => {
      throw new ApiError("csrf", "refused");
    };
    const invalid = async (): Promise<ProgressAnswer> => {
      throw new ApiError("invalid", "This asset is no longer available; refresh the publication");
    };
    const { calls, session } = harness([csrf, savedAnswer(1), invalid]);
    session.record(place(0.2));
    await settle();
    expect(session.getState().kind).toBe("token_refused");
    session.retry();
    await settle();
    expect(calls[1]?.body).toEqual(calls[0]?.body as ProgressRequest);
    session.record(place(0.3));
    await settle();
    expect(session.getState()).toEqual({ kind: "rejected", message: "This asset is no longer available; refresh the publication" });
    expect(calls).toHaveLength(3);
  });

  test("a later remote place is offered instead of overwritten, an earlier one is rebased and an undated one waits for a choice", async () => {
    const later = stored({ version: 5, observed_at: "2026-11-15T12:01:00.000Z", locator: place(0.9).locator });
    const earlier = stored({ version: 6, observed_at: "2026-11-15T11:59:00.000Z" });
    const undated = stored({ version: 8, observed_at: null });
    const conflict = (remote: StoredProgress) => async (): Promise<ProgressAnswer> => ({ kind: "conflict", progress: remote });
    const { calls, session, confirmed } = harness([conflict(later), conflict(earlier), savedAnswer(7), conflict(undated), savedAnswer(9)], stored({ version: 4 }));
    session.record(place(0.2));
    await settle();
    expect(session.getState()).toEqual({ kind: "remote", remote: later });
    expect(calls).toHaveLength(1);
    expect(confirmed).toEqual([later]);
    expect(session.useRemote()).toEqual(later);
    session.record(place(0.3));
    await settle();
    await settle();
    expect(calls.map((call) => [call.body.expected_version, call.body.client_mutation_id, call.body.observed_at])).toEqual([
      [4, "mutation-1", "2026-11-15T12:00:00.000Z"],
      [5, "mutation-2", "2026-11-15T12:00:00.001Z"],
      [6, "mutation-3", "2026-11-15T12:00:00.001Z"],
    ]);
    session.record(place(0.5));
    await settle();
    expect(session.getState()).toEqual({ kind: "conflict", remote: undated, local: place(0.5) });
    session.keepLocal();
    await settle();
    expect(calls[4]?.body).toEqual({ ...place(0.5), observed_at: "2026-11-15T12:00:00.003Z", expected_version: 8, client_mutation_id: "mutation-5", resolve_conflict: true });
    expect(session.getState().kind).toBe("saved");
    expect(confirmed.map((progress) => progress.version)).toEqual([5, 6, 7, 8, 9]);
  });

  test("nothing is recorded or sent once the account guard locks or the session stops, even when an answer arrives late", async () => {
    const gate = deferred<ProgressAnswer>();
    const { calls, guard, session } = harness([() => gate.promise]);
    session.record(place(0.2));
    await settle();
    guard.lock("account_changed");
    gate.resolve({ kind: "saved", progress: stored({ version: 9 }) });
    await settle();
    session.record(place(0.3));
    session.flush();
    await settle();
    expect(calls).toHaveLength(1);
    expect(session.getState().kind).not.toBe("saved");
  });
});

describe("a place heard by two writers", () => {
  test("keeps the exact observation time it is given, so an ebook and its audiobook record the same moment", async () => {
    const { session, calls } = harness([savedAnswer(2), savedAnswer(3)]);
    const first = session.record(place(0.2), NOW - 1000);
    expect(first).toBe(new Date(NOW - 1000).toISOString());
    expect(session.record(place(0.3), NOW, "2026-11-15T12:00:00.000Z")).toBe("2026-11-15T12:00:00.000Z");
    session.flush();
    await settle();
    expect(calls.map((call) => call.body.observed_at)).toEqual(["2026-11-15T12:00:00.000Z"]);
    expect(session.record(place(0.4), NOW)).toBe("2026-11-15T12:00:00.001Z");
    expect(session.record(place(0.5), NOW, "2026-11-15T11:59:59.000Z")).toBe("2026-11-15T12:00:00.002Z");
  });
});

describe("the progress contract", () => {
  test("a 409 answer is a conflict even though its body also carries a progress object", async () => {
    const remote = stored({ version: 2 });
    const server = new FakeServer().on("PUT", /progress$/, () => ({ status: 409, body: { account: ACCOUNT, error: "progress_conflict", progress: remote } }));
    const client = new ApiClient({ boot, guard: new AccountGuard(ACCOUNT), csrfToken: () => "token", fetcher: server.fetcher });
    const body: ProgressRequest = { ...place(0.2), observed_at: "2026-11-15T12:00:00.000Z", expected_version: 1, client_mutation_id: "m" };
    expect(await client.saveProgress("7", body)).toEqual({ kind: "conflict", progress: remote });
    expect(server.requests[0]?.headers["x-csrf-token"]).toBe("token");
    expect(server.requests[0]?.headers["x-shelfarr-account"]).toBe(ACCOUNT);
  });

  test("a saved place for another account locks the page instead of being accepted", async () => {
    const guard = new AccountGuard(ACCOUNT);
    const server = new FakeServer().on("PUT", /progress$/, () => ({ body: { account: "99", progress: stored() } }));
    const client = new ApiClient({ boot, guard, csrfToken: () => "token", fetcher: server.fetcher });
    await expect(client.saveProgress("7", { ...place(0.2), observed_at: "2026-11-15T12:00:00.000Z", expected_version: 0, client_mutation_id: "m" })).rejects.toThrow("The signed-in account changed");
    expect(guard.getState()).toEqual({ status: "account_changed" });
  });
});

function key(target: unknown, value: string, extra: Partial<KeyboardEvent> = {}): KeyboardEvent {
  return { key: value, target, defaultPrevented: false, isComposing: false, altKey: false, ctrlKey: false, metaKey: false, shiftKey: false, ...extra } as unknown as KeyboardEvent;
}

describe("reader keys", () => {
  test("arrow and page keys turn pages from the page, the book and buttons, never from editing controls or with modifiers", () => {
    document.body.innerHTML = '<button id="b">Next</button><select id="s"><option>1</option></select><input id="r" type="range"><textarea id="t"></textarea><div id="e" contenteditable="true"></div><div role="slider" id="v"></div>';
    expect(pageKey(key(document.body, "ArrowRight"))).toBe("next");
    expect(pageKey(key(document.body, "PageUp"))).toBe("previous");
    expect(pageKey(key(document.getElementById("b"), "ArrowLeft"))).toBe("previous");
    for (const id of ["s", "r", "t", "e", "v"]) expect(pageKey(key(document.getElementById(id), "ArrowRight"))).toBeNull();
    expect(pageKey(key(document.body, "ArrowRight", { altKey: true }))).toBeNull();
    expect(pageKey(key(document.body, "ArrowRight", { defaultPrevented: true }))).toBeNull();
    expect(pageKey(key(document.body, "ArrowRight", { isComposing: true }))).toBeNull();
  });

  test("Space plays or pauses only outside controls that already handle it", () => {
    document.body.innerHTML = '<button id="b">Play</button><a id="a" href="/x">x</a><input id="r" type="range">';
    expect(playKey(key(document.body, " "))).toBe(true);
    for (const id of ["b", "a", "r"]) expect(playKey(key(document.getElementById(id), " "))).toBe(false);
    expect(playKey(key(document.body, " ", { shiftKey: true }))).toBe(false);
  });
});

describe("Go reader links", () => {
  test("EPUBs and audiobooks open the Go reader; PDF and comic files do not", () => {
    expect(goReaderLink(detail(), "/preview")).toBe("/preview/library/7/read");
    expect(goReaderLink(detail({ action: "listen", book_type: "audiobook" }), "/preview")).toBe("/preview/library/7/read");
    expect(goReaderLink(detail({ files: [{ id: OTHER, filename: "b.pdf", format: "pdf", media_type: "application/pdf", size_bytes: 1, position: 0, page_count: null }] }), "/preview")).toBeNull();
    expect(goReaderLink(detail({ availability: "unavailable" }), "/preview")).toBeNull();
    expect(goSummaryReaderLink(summary(), "/preview")).toBe("/preview/library/7/read");
    expect(goSummaryReaderLink(summary({ format_label: "PDF" }), "/preview")).toBeNull();
    expect(goSummaryReaderLink(summary({ format_label: "Comic" }), "/preview")).toBeNull();
  });

  test("the reader address names exactly one book under the mount, in the runtime's own form", () => {
    expect(readerPublicationId("/preview/library/12/read", "/preview", "go")).toBe("12");
    for (const path of ["/preview/library/012/read", "/preview/library/12/read/", "/preview/library/12", "/other/library/12/read", "/preview/library/12/read?x", "/preview/read/12"]) expect(readerPublicationId(path, "/preview", "go")).toBeNull();
    expect(readerPublicationId("/preview/read/12", "/preview", "rails")).toBe("12");
    for (const path of ["/preview/read/012", "/preview/read/12/", "/preview/read/downloads", "/other/read/12", "/preview/library/12/read"]) expect(readerPublicationId(path, "/preview", "rails")).toBeNull();
  });

  test("the engine must come from this server and expose the expected engine", async () => {
    await expect(loadEngine("https://evil.test/engine.js", async () => ({}))).rejects.toThrow("must come from this server");
    await expect(loadEngine("/preview/assets/reader-engine.js", async () => ({ ePub: 1 }))).rejects.toThrow("not the expected one");
    const imported: string[] = [];
    const purifier = Object.assign(() => undefined, { sanitize: () => "", addHook: () => undefined, removeHook: () => undefined });
    const engine = await loadEngine("/preview/assets/reader-engine.js?x=1", async (address) => {
      imported.push(address);
      return { ePub: () => null, DOMPurify: purifier };
    });
    expect(imported).toEqual(["/preview/assets/reader-engine.js"]);
    expect(typeof engine.ePub).toBe("function");
  });
});

class FakeAudio extends EventTarget {
  volume = 1;
  muted = false;
  currentTime = 0;
  duration = 24;
  paused = true;
  ended = false;
  playbackRate = 1;
  defaultPlaybackRate = 1;
  src = "";
  reject: DOMException | null = null;
  load() {
    this.currentTime = 0;
    queueMicrotask(() => this.dispatchEvent(new Event("loadedmetadata")));
  }
  async play() {
    if (this.reject) throw this.reject;
    this.paused = false;
    this.dispatchEvent(new Event("playing"));
  }
  pause() {
    if (this.paused) return;
    this.paused = true;
    this.dispatchEvent(new Event("pause"));
  }
  getAttribute(name: string) {
    return name === "src" ? this.src : null;
  }
  removeAttribute() {
    this.src = "";
  }
}

const audioTracks = [
  { id: ASSET, filename: "Part 1.wav", format: "wav", media_type: "audio/wav", size_bytes: 10, position: 0, url: "/preview/api/v1/accounts/42/library/8/assets/a" },
  { id: OTHER, filename: "Part 2.wav", format: "wav", media_type: "audio/wav", size_bytes: 10, position: 1, url: "/preview/api/v1/accounts/42/library/8/assets/b" },
];

describe("the audiobook player rules", () => {
  const tracks = [
    { id: ASSET, filename: "Part 1.wav", format: "wav", media_type: "audio/wav", size_bytes: 10, position: 0, url: "/preview/api/v1/accounts/42/library/8/assets/a" },
    { id: OTHER, filename: "Part 2.wav", format: "wav", media_type: "audio/wav", size_bytes: 10, position: 1, url: "/preview/api/v1/accounts/42/library/8/assets/b" },
  ];

  test("reopening restores silently, a refused play is shown without saving, and Play after a pause rewinds once without re-dating the saved place", async () => {
    const element = new FakeAudio();
    const recorded: unknown[] = [];
    const saved = stored({ asset_id: OTHER, locator: null, position_seconds: 12 });
    const player = new AudioSession(element as unknown as HTMLAudioElement, tracks, saved, { record: (value) => recorded.push(value), flush: () => undefined, failed: () => undefined });
    await settle();
    expect(player.getState()).toMatchObject({ track: 1, ready: true, position: 12 });
    expect(element.src).toBe(tracks[1]?.url ?? "");
    element.reject = new DOMException("blocked", "NotAllowedError");
    await player.play();
    expect(player.getState().problem).toBe("blocked");
    expect(element.currentTime).toBe(12);
    player.settle();
    expect(recorded).toEqual([]);
    element.reject = null;
    await player.play();
    expect(element.currentTime).toBe(7);
    element.currentTime = 10;
    player.pause();
    expect(recorded).toEqual([]);
    await player.play();
    element.currentTime = 13;
    player.pause();
    expect(recorded).toEqual([{ asset_id: OTHER, position_seconds: 13 }]);
    player.destroy();
  });

  test("seeking and choosing a track are deliberate places; a natural end continues on the next track", async () => {
    const element = new FakeAudio();
    const recorded: unknown[] = [];
    const player = new AudioSession(element as unknown as HTMLAudioElement, tracks, null, { record: (value) => recorded.push(value), flush: () => undefined, failed: () => undefined });
    await settle();
    player.seek(9);
    expect(recorded).toEqual([{ asset_id: ASSET, position_seconds: 9 }]);
    await player.play();
    element.currentTime = 24;
    element.paused = true;
    element.dispatchEvent(new Event("pause"));
    element.dispatchEvent(new Event("ended"));
    await settle();
    expect(recorded).toEqual([{ asset_id: ASSET, position_seconds: 9 }, { asset_id: ASSET, position_seconds: 24 }, { asset_id: OTHER, position_seconds: 0 }]);
    expect(player.getState().track).toBe(1);
    player.chooseTrack(0, false);
    expect(recorded.at(-1)).toEqual({ asset_id: ASSET, position_seconds: 0 });
    player.setRate(1.5);
    expect(recorded).toHaveLength(4);
    player.destroy();
  });
});

describe("audiobook volume", () => {
  test("the volume slider and mute keep each other in step, and unmuting silence brings the sound back", async () => {
    const element = new FakeAudio();
    const player = new AudioSession(element as unknown as HTMLAudioElement, audioTracks, null, { record: () => undefined, flush: () => undefined, failed: () => undefined });
    expect(player.getState()).toMatchObject({ volume: 1, muted: false });
    await settle();
    player.setVolume(0.4);
    player.toggleMute();
    player.setVolume(0);
    expect([element.muted, element.volume]).toEqual([true, 0]);
    player.setVolume(0.6);
    expect([element.muted, element.volume]).toEqual([false, 0.6]);
    player.toggleMute();
    player.toggleMute();
    expect([element.muted, element.volume]).toEqual([false, 0.6]);
    player.setVolume(-1);
    expect([element.muted, element.volume]).toEqual([false, 0]);
    player.toggleMute();
    expect([element.muted, element.volume]).toEqual([true, 0]);
    player.toggleMute();
    expect([element.muted, element.volume]).toEqual([false, 1]);
    player.setVolume(3);
    expect(player.getState()).toMatchObject({ volume: 1, muted: false });
    player.destroy();
  });
});

describe("audiobook chapters and times", () => {
  const timed = (duration_seconds: number | null, chapters: { title: string | null; start_seconds: number; end_seconds: number }[] = []) => ({ duration_seconds, chapters });

  test("a typed time is minutes and seconds or hours, minutes and seconds, and nothing looser", () => {
    expect(["0:00", "7:05", "75:00", "1:02:03", " 10:00:59 ", "0:25:03"].map(parseClock)).toEqual([0, 425, 4500, 3723, 36059, 1503]);
    expect(["", "12", "1:2", "1:60", "1:02:60", "-1:00", "1.5:00", "1:00:00:00", "a:bc", "1:02:3"].map(parseClock)).toEqual(Array(10).fill(null));
  });

  test("a track's chapters keep only usable ranges, in start order, ending at the track's real length", () => {
    const asset = { ...audioTracks[0]!, audio_timeline: timed(100, [{ title: "  Late ", start_seconds: 60, end_seconds: 140 }, { title: "", start_seconds: 0, end_seconds: 30 }, { title: "Empty", start_seconds: 30, end_seconds: 30 }, { title: "Past the end", start_seconds: 95, end_seconds: 120 }]) };
    expect(trackChapters(asset, 90)).toEqual([{ title: null, start: 0, end: 30 }, { title: "Late", start: 60, end: 90 }]);
    expect(trackChapters(asset, Number.NaN)).toEqual([{ title: null, start: 0, end: 30 }, { title: "Late", start: 60, end: 140 }, { title: "Past the end", start: 95, end: 120 }]);
    expect(trackChapters(audioTracks[0], 24)).toEqual([]);
    expect(trackChapters(undefined, 24)).toEqual([]);
  });

  test("the current chapter contains the position, and gaps use track seeking", () => {
    const chapters = [{ title: "A", start: 5, end: 60 }, { title: "B", start: 60, end: 100 }, { title: "C", start: 120, end: 200 }];
    expect([0, 5, 59.98, 59.995, 60, 110, 500].map((position) => chapterAt(chapters, position))).toEqual([null, 0, 0, 1, 1, null, null]);
    expect(chapterAt([], 10)).toBeNull();
    expect(segmentAt(chapters, 110, 300)).toEqual({ start: 0, end: 300, chapter: null });
    expect(segmentAt([], 10, 24)).toEqual({ start: 0, end: 24, chapter: null });
    expect(segmentAt([], 10, Number.NaN)).toEqual({ start: 0, end: 0, chapter: null });
  });

  test("time left in the book is known only when every remaining track's length is", () => {
    const book = [
      { ...audioTracks[0]!, audio_timeline: timed(null) },
      { ...audioTracks[1]!, audio_timeline: timed(600) },
      { ...audioTracks[1]!, id: "c".repeat(64), audio_timeline: timed(30.5) },
    ];
    expect(bookRemaining(book, 0, 100, 400)).toBe(930.5);
    expect(bookRemaining(book, 0, 100, Number.NaN)).toBeNull();
    expect(bookRemaining(book, 1, 650, Number.NaN)).toBe(30.5);
    expect(bookRemaining(book, 2, 10, 30.5)).toBe(20.5);
    expect(bookRemaining([book[0]!, audioTracks[1]!], 0, 0, 400)).toBeNull();
  });

  test("an asset's timeline is optional, and one the client cannot read is dropped instead of failing the reader", () => {
    const publication = (audio_timeline: unknown) => ({ id: "8", title: "T", author: null, book_type: "audiobook", content_kind: "book", reading_status: "unread", assets: [{ ...audioTracks[0], audio_timeline }], other_formats: [], progress: null });
    const parsed = (audio_timeline: unknown) => readerEnvelopeSchema.parse({ account: ACCOUNT, publication: publication(audio_timeline) }).publication.assets[0]?.audio_timeline;
    const valid = timed(24, [{ title: null, start_seconds: 0, end_seconds: 24 }]);
    expect(parsed(valid)).toEqual(valid);
    expect(parsed(undefined)).toBeUndefined();
    for (const broken of [null, timed(-1), { duration_seconds: 24 }, timed(24, [{ title: 3, start_seconds: 0, end_seconds: 4 } as never]), timed(24, [{ title: null, start_seconds: "0", end_seconds: 4 } as never])]) expect(parsed(broken)).toBeUndefined();
  });
});

describe("review regressions", () => {
  test("a place made while an older write is in flight is never sent with a guessed version; leaving waits for it in order", async () => {
    const gate = deferred<ProgressAnswer>();
    const { calls, session, tick } = harness([() => gate.promise, savedAnswer(5)], stored({ version: 3 }));
    session.record(place(0.2));
    await settle();
    tick(2000);
    session.record(place(0.3));
    session.flush({ keepalive: true });
    await settle();
    expect(calls).toHaveLength(1);
    expect(session.unsaved).toBe(true);
    const leaving = session.drain(2000);
    gate.resolve({ kind: "saved", progress: stored({ version: 4 }) });
    await leaving;
    expect(calls.map((call) => [call.body.locator?.locations?.progression, call.body.expected_version])).toEqual([
      [0.2, 3],
      [0.3, 4],
    ]);
    expect(session.unsaved).toBe(false);
  });

  test("a native place with a null CFI and fraction is a valid reader publication", () => {
    const publication = { id: "7", title: "T", author: null, book_type: "ebook", content_kind: "book", reading_status: "in_progress", assets: [], other_formats: [], progress: stored({ locator: { href: "index.html", type: "application/xhtml+xml", locations: { progression: 0.5, cfi: null, position: null } } as never }) };
    expect(readerEnvelopeSchema.safeParse({ account: ACCOUNT, publication }).success).toBe(true);
  });

  test("Back returns to the Library entry the reader was opened from, or to the book", () => {
    const origin = "http://shelf.test";
    expect(backTarget(`${origin}/preview/library?type=ebook&sort=title`, "7", "/preview", origin)).toEqual({ href: "/preview/library?type=ebook&sort=title", label: "Back to the library", returns: true });
    expect(backTarget(`${origin}/preview/library/7`, "7", "/preview", origin)).toEqual({ href: "/preview/library/7", label: "Back to the book", returns: true });
    expect(backTarget("https://elsewhere.test/preview/library", "7", "/preview", origin)).toEqual({ href: "/preview/library/7", label: "Back to the book", returns: false });
    expect(backTarget("", "7", "/preview", origin)).toEqual({ href: "/preview/library/7", label: "Back to the book", returns: false });
  });

  test("a refused automatic play on the next track saves nothing until that track really plays", async () => {
    const element = new FakeAudio();
    const recorded: unknown[] = [];
    const player = new AudioSession(element as unknown as HTMLAudioElement, audioTracks, null, { record: (value) => recorded.push(value), flush: () => undefined, failed: () => undefined });
    await settle();
    await player.play();
    element.currentTime = 24;
    element.paused = true;
    element.reject = new DOMException("blocked", "NotAllowedError");
    element.dispatchEvent(new Event("pause"));
    element.dispatchEvent(new Event("ended"));
    await settle();
    await settle();
    expect(player.getState()).toMatchObject({ track: 1, problem: "blocked" });
    expect(recorded).toEqual([{ asset_id: ASSET, position_seconds: 24 }]);
    element.reject = null;
    await player.play();
    expect(recorded).toEqual([{ asset_id: ASSET, position_seconds: 24 }, { asset_id: OTHER, position_seconds: 0 }]);
    player.destroy();
  });

  test("leaving during a refused automatic transition saves nothing for the unplayed track", async () => {
    const element = new FakeAudio();
    const recorded: unknown[] = [];
    const player = new AudioSession(element as unknown as HTMLAudioElement, audioTracks, null, { record: (value) => recorded.push(value), flush: () => undefined, failed: () => undefined });
    await settle();
    await player.play();
    element.currentTime = 24;
    element.paused = true;
    element.reject = new DOMException("blocked", "NotAllowedError");
    element.dispatchEvent(new Event("pause"));
    element.dispatchEvent(new Event("ended"));
    await settle();
    await settle();
    player.settle();
    player.pause();
    expect(recorded).toEqual([{ asset_id: ASSET, position_seconds: 24 }]);
    player.destroy();
  });

  test("a play attempt overtaken by a track change does not move the new track", async () => {
    const element = new FakeAudio();
    const pending = deferred<void>();
    const player = new AudioSession(element as unknown as HTMLAudioElement, audioTracks, null, { record: () => undefined, flush: () => undefined, failed: () => undefined });
    await settle();
    element.currentTime = 32;
    element.play = () => pending.promise;
    const attempt = player.play();
    player.chooseTrack(1, false);
    pending.reject(new DOMException("aborted", "AbortError"));
    await attempt;
    await settle();
    expect(element.currentTime).toBe(0);
    expect(player.getState().problem).toBeNull();
    player.destroy();
  });

  test("a refused play keeps a paused seek exact for the next successful play", async () => {
    const element = new FakeAudio();
    const player = new AudioSession(element as unknown as HTMLAudioElement, audioTracks, null, { record: () => undefined, flush: () => undefined, failed: () => undefined });
    await settle();
    player.seek(12);
    element.reject = new DOMException("blocked", "NotAllowedError");
    await player.play();
    expect(element.currentTime).toBe(12);
    element.reject = null;
    await player.play();
    expect(element.currentTime).toBe(12);
    player.destroy();
  });
});

type Listener = (location: unknown) => void;
type FakeLocation = { start: { cfi: string; href: string; index: number; displayed: { page: number; total: number } } };

function pageAt(page: number): FakeLocation {
  return { start: { cfi: `epubcfi(/6/2!/4/${page * 2}/1:0)`, href: "one.xhtml", index: 0, displayed: { page, total: 4 } } };
}

function fakeEngine(options: { now: { value: number }; contents?: () => unknown[]; location?: FakeLocation; places?: (target: string | undefined) => FakeLocation | null; slowNext?: (advance: () => void) => Promise<void>; broken?: string; lateBroken?: string }) {
  const displayed: (string | undefined)[] = [];
  const listeners: Record<string, Listener> = {};
  const hooks: ((contents: unknown) => void)[] = [];
  let abandoned: (() => void) | null = null;
  let current: FakeLocation = options.location ?? pageAt(1);
  const themed: { defaults: Record<string, Record<string, string>>[]; overrides: Record<string, string>; priority: Record<string, boolean | undefined> } = { defaults: [], overrides: {}, priority: {} };
  const rendition = {
    display: async (target?: string) => {
      const release = abandoned;
      abandoned = null;
      release?.();
      displayed.push(target);
      if (target !== undefined && target === options.lateBroken) {
        setTimeout(() => listeners["displayerror"]?.(new Error("missing section")), 20);
        await new Promise<void>((resolve) => {
          abandoned = resolve;
        });
      }
      if (target !== undefined && target === options.broken) {
        listeners["displayerror"]?.(new Error("missing section"));
        await new Promise<void>((resolve) => {
          abandoned = resolve;
        });
      }
      const next = options.places?.(target);
      if (next) current = next;
    },
    next: async () => {
      const advance = () => {
        current = pageAt(Math.min(4, current.start.displayed.page + 1));
      };
      if (options.slowNext) await options.slowNext(advance);
      else advance();
      setTimeout(() => listeners["relocated"]?.(current), 0);
    },
    prev: async () => undefined,
    on: (event: string, listener: Listener) => {
      listeners[event] = listener;
    },
    hooks: { content: { register: (hook: (contents: unknown) => void) => hooks.push(hook) } },
    themes: {
      default: (rules: Record<string, Record<string, string>>) => themed.defaults.push(rules),
      fontSize: (size: string) => (themed.overrides["font-size"] = size),
      override: (name: string, value: string, priority?: boolean) => {
        themed.overrides[name] = value;
        themed.priority[name] = priority;
      },
      removeOverride: (name: string) => delete themed.overrides[name],
    },
    getContents: () => (options.contents ? options.contents() : []),
    currentLocation: () => current,
    getRange: () => null,
    views: () => ({ all: () => [] }),
    reportLocation: async () => undefined,
  };
  const opened: unknown[][] = [];
  const unpacked: unknown[] = [];
  const book = {
    open: async (...input: unknown[]) => {
      opened.push(input);
      if (input[1] === "directory") book.unpack({ manifest: { text: { type: "application/xhtml+xml" }, css: { type: "text/css" }, narration: { type: "audio/mpeg" }, overlay: { type: "application/smil+xml" }, film: { type: "video/mp4" } } });
    },
    unpack: (packaging: unknown) => unpacked.push(packaging),
    spine: { length: 3, spineItems: [], get: () => ({ href: "one.xhtml", index: 1 }) },
    loaded: { navigation: Promise.resolve({ toc: [] }) },
    resolve: (href: string) => href,
    path: { relative: (path: string) => path.replace(/^\//, "") },
    renderTo: () => rendition,
    destroy: () => undefined,
  };
  const purifier = Object.assign(() => undefined, { sanitize: (html: string) => html, addHook: () => undefined, removeHook: () => undefined });
  const created: unknown[][] = [];
  return { engine: { ePub: (...input: unknown[]) => (created.push(input), book), DOMPurify: purifier } as unknown as ReaderEngine, book, created, displayed, hooks, opened, unpacked, themed };
}

const progressionOf = (value: unknown) => (value as { locator: { locations: { cfi: string } } }).locator.locations.cfi;

describe("EPUB session review regressions", () => {
  test("page colours change only while the book is open, and win over the book's own colours", async () => {
    const { engine, themed } = fakeEngine({ now: { value: 0 } });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    session.changeColors({ ink: "#111", surface: "#eee" });
    expect(themed.defaults).toEqual([]);
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    session.changeColors({ ink: "#111", surface: "#eee" });
    expect([themed.overrides["color"], themed.overrides["background"]]).toEqual(["#111", "#eee"]);
    expect(themed.priority).toMatchObject({ color: true, background: true });
    expect(themed.defaults.at(-1)?.["body"]?.["color"]).toBe("#111 !important");
    session.destroy();
    session.changeColors({ ink: "#222", surface: "#ddd" });
    expect(themed.overrides["color"]).toBe("#111");
  });

  test("queued turns during a slow render are each saved with their own input time, and a turn that moves nothing saves nothing", async () => {
    const now = { value: 0 };
    const releases: (() => void)[] = [];
    const { engine } = fakeEngine({ now, slowNext: (advance) => new Promise<void>((resolve) => releases.push(() => { advance(); resolve(); })) });
    const moved: [string, number][] = [];
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: (value, at) => moved.push([progressionOf(value), at]), key: () => undefined, failed: () => undefined }, () => now.value);
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    session.next();
    now.value = 4000;
    session.next();
    now.value = 5000;
    session.previous();
    await settle();
    releases.shift()?.();
    await settle();
    releases.shift()?.();
    await settle();
    expect(moved).toEqual([
      [pageAt(2).start.cfi, 0],
      [pageAt(3).start.cfi, 4000],
    ]);
    session.destroy();
  });

  test("a turn still running when another device's place in an unlisted file is chosen saves nothing but keeps the page it reached for reflow", async () => {
    const releases: (() => void)[] = [];
    const { engine, displayed } = fakeEngine({ now: { value: 0 }, slowNext: (advance) => new Promise<void>((resolve) => releases.push(() => { advance(); resolve(); })) });
    const moved: unknown[] = [];
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: (value) => moved.push(value), key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    session.next();
    await settle();
    session.forgetMoves();
    releases.shift()?.();
    await settle();
    expect(moved).toEqual([]);
    await session.changeTextSize(10);
    expect(displayed.at(-1)).toBe(pageAt(2).start.cfi);
    session.destroy();
  });

  test("a turn that lands on the same place while another device's place is chosen keeps the exact reading anchor", async () => {
    const releases: (() => void)[] = [];
    const exact = "epubcfi(/6/2!/4/8/1:72)";
    const { engine, displayed } = fakeEngine({ now: { value: 0 }, location: pageAt(4), slowNext: () => new Promise<void>((resolve) => releases.push(resolve)) });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), { href: "one.xhtml", locations: { cfi: exact } }, { ink: "#000", surface: "#fff" });
    session.next();
    await settle();
    session.forgetMoves();
    releases.shift()?.();
    await settle();
    await session.changeTextSize(10);
    expect(displayed.at(-1)).toBe(exact);
    session.destroy();
  });

  test("a turn still running when another device's place is adopted records nothing", async () => {
    const releases: (() => void)[] = [];
    const { engine } = fakeEngine({ now: { value: 0 }, slowNext: (advance) => new Promise<void>((resolve) => releases.push(() => { advance(); resolve(); })) });
    const moved: unknown[] = [];
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: (value) => moved.push(value), key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    session.next();
    await settle();
    const adopted = session.showRemote({ href: "one.xhtml", locations: { cfi: "epubcfi(/6/2!/4/2/1:0)" } });
    releases.shift()?.();
    await adopted;
    await settle();
    expect(moved).toEqual([]);
    session.next();
    await settle();
    releases.shift()?.();
    await settle();
    expect(moved).toHaveLength(1);
    session.destroy();
  });

  test("a chapter the engine cannot display is reported and does not stall later moves", async () => {
    const failures: string[] = [];
    const moved: unknown[] = [];
    const { engine, displayed } = fakeEngine({ now: { value: 0 }, broken: "missing.xhtml" });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: (value) => moved.push(value), key: () => undefined, failed: (message) => failures.push(message) });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    session.chooseChapter("missing.xhtml");
    await settle();
    session.chooseChapter("two.xhtml");
    await settle();
    session.next();
    await settle();
    expect(failures).toEqual(["This chapter couldn't be opened."]);
    expect(displayed.filter((target) => target === "missing.xhtml")).toEqual(["missing.xhtml"]);
    expect(displayed.at(-1)).toBe("two.xhtml");
    expect(moved).toHaveLength(1);
    session.destroy();
  });

  test("an in-book link to a file whose name holds an encoded # opens that file", async () => {
    const { engine, displayed, hooks } = fakeEngine({ now: { value: 0 } });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    const book = document.implementation.createHTMLDocument("section");
    book.body.innerHTML = '<a href="http://shelf.test/OEBPS/special%23chapter.xhtml">next</a>';
    hooks[0]?.({ document: book, window: { frameElement: null, getSelection: () => null }, sectionIndex: 1, cfiFromNode: () => "", cfiFromRange: () => "" });
    book.querySelector("a")?.click();
    await settle();
    expect(displayed).toContain("OEBPS/special%23chapter.xhtml");
    session.destroy();
  });

  test("an unusable CFI from another app falls back to its chapter fraction", async () => {
    document.body.innerHTML = '<p><img alt="Image 1"></p><p><img alt="Image 2"></p><p><img alt="Image 3"></p><p><img alt="Image 4"></p><p><img alt="Image 5"></p>';
    const contents = { document, window, sectionIndex: 1, cfiFromNode: (node: Element) => `cfi:${node.getAttribute("alt")}`, cfiFromRange: () => "cfi:text" };
    const { engine, displayed } = fakeEngine({ now: { value: 0 }, contents: () => [contents] });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), { href: "index.html", locations: { progression: 0.6, cfi: { vendor: "x" } } }, { ink: "#000", surface: "#fff" });
    expect(displayed.at(-1)).toBe("cfi:Image 4");
    session.destroy();
  });

  test("a turn is saved with the time of the key press, not the later relocation", async () => {
    const now = { value: 1000 };
    const { engine } = fakeEngine({ now, slowNext: async (advance) => { await settle(); now.value = 5000; advance(); } });
    const moved: [unknown, number][] = [];
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: (value, at) => moved.push([value, at]), key: () => undefined, failed: () => undefined }, () => now.value);
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    session.next();
    await settle();
    await settle();
    expect(moved).toHaveLength(1);
    expect(moved[0]?.[1]).toBe(1000);
    session.destroy();
  });

  test("adopting another device's chapter fraction shows the same picture as opening it", async () => {
    document.body.innerHTML = '<p><img alt="Image 1"></p><p><img alt="Image 2"></p><p><img alt="Image 3"></p><p><img alt="Image 4"></p><p><img alt="Image 5"></p>';
    const contents = { document, window, sectionIndex: 1, cfiFromNode: (node: Element) => `cfi:${node.getAttribute("alt")}`, cfiFromRange: () => "cfi:text" };
    const { engine, displayed } = fakeEngine({ now: { value: 0 }, contents: () => [contents] });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    const locator = { href: "index.html", type: "application/xhtml+xml", locations: { progression: 0.6, cfi: null } };
    await session.open(new ArrayBuffer(1), locator, { ink: "#000", surface: "#fff" });
    const opened = displayed.at(-1);
    displayed.length = 0;
    await session.showRemote(locator);
    expect(opened).toBe("cfi:Image 4");
    expect(displayed.at(-1)).toBe("cfi:Image 4");
    session.destroy();
  });

  test("a table-of-contents entry inside a chapter finds its sanitised anchor", async () => {
    document.body.innerHTML = '<p>Start</p><p id="user-content-ending">The ending</p>';
    const contents = { document, window, sectionIndex: 2, cfiFromNode: () => "cfi:node", cfiFromRange: () => "cfi:ending" };
    const at = (cfi: string, page: number) => ({ start: { cfi, href: "three.xhtml", index: 2, displayed: { page, total: 3 } } });
    const now = { value: 700 };
    const { engine, displayed } = fakeEngine({
      now,
      contents: () => [contents],
      location: at("epubcfi(/6/6!/4/30/1:0)", 2),
      places: (target) => (target === "cfi:ending" ? at("epubcfi(/6/6!/4/40/1:0)", 3) : target === "three.xhtml" ? at("epubcfi(/6/6!/4/2/1:0)", 1) : null),
    });
    const moved: [unknown, number][] = [];
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: (value, when) => moved.push([value, when]), key: () => undefined, failed: () => undefined }, () => now.value);
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    displayed.length = 0;
    session.chooseChapter("three.xhtml#ending");
    now.value = 4000;
    await settle();
    expect(displayed).toContain("three.xhtml");
    expect(displayed.at(-1)).toBe("cfi:ending");
    expect(moved).toEqual([[{ asset_id: ASSET, locator: { href: "three.xhtml", type: "application/xhtml+xml", locations: { progression: 2 / 3, totalProgression: (2 + 2 / 3) / 3, cfi: "epubcfi(/6/6!/4/40/1:0)" } } }, 700]]);
    session.destroy();
  });
});

describe("EPUB session with read-along narration", () => {
  const hooks = (playing: boolean, heard: string | null = null) => {
    const calls: string[] = [];
    return {
      calls,
      narration: {
        playing: () => playing,
        heardAnchor: () => heard,
        browsing: () => void calls.push("browsing"),
        readOn: () => void calls.push("readOn"),
        shown: () => void calls.push("shown"),
      },
    };
  };

  test("a narrated EPUB is read entry by entry from the manifest's resources, without its narration, overlays or video", async () => {
    const { engine, opened, unpacked } = fakeEngine({ now: { value: 0 } });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    await session.open({ directory: "/preview/api/v1/accounts/42/library/8/assets/a/read_along/resources/" }, null, { ink: "#000", surface: "#fff", highlight: "#fe0" });
    expect(opened).toEqual([[`${window.location.origin}/preview/api/v1/accounts/42/library/8/assets/a/read_along/resources/`, "directory"]]);
    expect(unpacked).toEqual([{ manifest: { text: { type: "application/xhtml+xml" }, css: { type: "text/css" } } }]);
    session.destroy();
  });

  test("turning a page while narration plays is browsing and saves nothing; while paused it is reading and saved", async () => {
    const { engine } = fakeEngine({ now: { value: 0 } });
    const moved: unknown[] = [];
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: (value) => moved.push(value), key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    const playing = hooks(true);
    session.attach(playing.narration);
    session.next();
    await settle();
    expect(moved).toEqual([]);
    expect(playing.calls).toEqual(["browsing"]);

    const paused = hooks(false);
    session.attach(paused.narration);
    session.next();
    await settle();
    expect(moved.map(progressionOf)).toEqual([pageAt(3).start.cfi]);
    expect(paused.calls).toEqual(["readOn"]);
    session.destroy();
  });

  test("another place whose section fails to load is refused instead of stalling later page turns", async () => {
    const { engine } = fakeEngine({ now: { value: 0 }, broken: "two.xhtml" });
    const moved: unknown[] = [];
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: (value) => moved.push(value), key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    const stalled = new Promise((resolve) => setTimeout(() => resolve("still waiting"), 500));
    await expect(Promise.race([session.showRemote({ href: "two.xhtml", locations: {} }), stalled])).rejects.toThrow("missing section");
    session.next();
    await settle();
    expect(moved.map(progressionOf)).toEqual([pageAt(2).start.cfi]);
    session.destroy();
  });

  test("a narration step whose section fails to load does not stall later layout", async () => {
    const { engine, displayed } = fakeEngine({ now: { value: 0 }, broken: "two.xhtml" });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    await session.follow("two.xhtml", "c9", () => true);
    await session.changeTextSize(10);
    expect(displayed.at(-1)).toBe(pageAt(1).start.cfi);
    session.destroy();
  });

  test("a narration step whose section fails cannot fail the place chosen after it", async () => {
    const { engine } = fakeEngine({ now: { value: 0 }, lateBroken: "two.xhtml" });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    const followed = session.follow("two.xhtml", "c9", () => true);
    const chosen = session.showRemote({ href: "one.xhtml", locations: { cfi: "epubcfi(/6/2!/4/2/1:0)" } });
    await followed;
    const stalled = new Promise((resolve) => setTimeout(() => resolve("still waiting"), 500));
    expect(await Promise.race([chosen, stalled])).toBeUndefined();
    session.destroy();
  });

  test("a streamed section that fails to load tells the reader to reload instead of leaving the page silent", async () => {
    const { engine } = fakeEngine({ now: { value: 0 }, broken: "preview/api/v1/accounts/42/library/8/assets/a/read_along/resources/two.xhtml" });
    const unavailable: string[] = [];
    const failures: string[] = [];
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: (message) => failures.push(message), unavailable: (message) => unavailable.push(message) });
    await session.open({ directory: "/preview/api/v1/accounts/42/library/8/assets/a/read_along/resources/" }, null, { ink: "#000", surface: "#fff" });
    await expect(session.showRemote({ href: "two.xhtml", locations: {} })).rejects.toThrow("missing section");
    expect(unavailable).toEqual(["Part of this book couldn't be loaded from the server. Check your connection, then reload the page to keep reading."]);
    expect(failures).toEqual([]);
    session.destroy();
  });

  test("a return to the narration still queued behind a page turn is dropped when another place is chosen", async () => {
    const releases: (() => void)[] = [];
    const { engine, displayed } = fakeEngine({ now: { value: 0 }, slowNext: (advance) => new Promise<void>((resolve) => releases.push(() => { advance(); resolve(); })) });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    session.next();
    await settle();
    const followed = session.follow("two.xhtml", "c9", () => true);
    const chosen = session.showRemote({ href: "one.xhtml", locations: { cfi: "epubcfi(/6/2!/4/2/1:0)" } });
    releases.shift()?.();
    await followed;
    await chosen;
    expect(displayed).not.toContain("two.xhtml");
    expect(displayed.at(-1)).toBe("epubcfi(/6/2!/4/2/1:0)");
    session.destroy();
  });

  test("Go there on a later audiobook place wins over a page turn that was still rendering", async () => {
    const releases: (() => void)[] = [];
    const { engine, displayed } = fakeEngine({ now: { value: 0 }, slowNext: (advance) => new Promise<void>((resolve) => releases.push(() => { advance(); resolve(); })) });
    const moved: unknown[] = [];
    const text = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: (value) => moved.push(value), key: () => undefined, failed: () => undefined });
    await text.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    const generation = "c".repeat(64);
    const audioAsset = "d".repeat(64);
    const prepared = readAlong.prepareManifest(
      {
        version: 1, generation, source: "imported", ebook_asset_id: ASSET, package_path: "OEBPS/content.opf",
        text: [{ href: "OEBPS/chapter1.xhtml" }, { href: "OEBPS/chapter2.xhtml" }],
        audio: [{ kind: "publication_asset", asset_id: audioAsset, url: `/preview/api/v1/accounts/42/library/8/assets/a/read_along/audio/${audioAsset}` }],
        cue_fields: ["text", "fragment", "audio", "begin_ms", "end_ms"],
        cues: [[0, "c0", 0, 500, 1800], [1, "c2", 0, 4000, 5800]],
        coverage: {}, resources: [], resources_bytes: 1, resources_url: "/preview/api/v1/accounts/42/library/8/assets/a/read_along/resources/",
      },
      { assetId: ASSET, generation },
    );
    const element = new FakeAudio();
    const later = stored({ asset_id: audioAsset, locator: null, position_seconds: 4.5, observed_at: "2026-11-15T11:30:00.000Z" });
    const paired = { record: () => null, flush: () => undefined, drain: async () => undefined, subscribe: () => () => undefined, getState: () => ({ kind: "idle" }) } as unknown as ProgressSession;
    const narration = new NarrationSession({ prepared, audio: element as unknown as HTMLAudioElement, text, assetId: ASSET, record: () => null, flush: () => undefined, paired: { id: "9", title: "Spoken", progress: later, session: paired } });
    text.attach(narration);
    await narration.place({ href: "OEBPS/chapter1.xhtml", type: "application/xhtml+xml", locations: { fragments: ["c0"], readAlong: { generation, audio: 0, offset_ms: 600 } } }, "2026-11-15T11:00:00.000Z");
    expect(narration.getState().offer).toBe(true);
    text.next();
    await settle();
    const chosen = narration.useOffer();
    releases.shift()?.();
    await chosen;
    await settle();
    expect(moved).toEqual([]);
    expect(displayed).toContain("OEBPS/chapter2.xhtml");
    expect(element.currentTime).toBe(4.5);
    narration.close();
    text.destroy();
  });

  test("a text size change while the text follows the narration shows the cue being heard", async () => {
    const { engine, displayed } = fakeEngine({ now: { value: 0 } });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
    session.attach(hooks(true, "epubcfi(/6/2!/4[c3]/1:0)").narration);
    await session.changeTextSize(10);
    expect(displayed.at(-1)).toBe("epubcfi(/6/2!/4[c3]/1:0)");
    session.destroy();
  });
});

describe("EPUB session boundaries", () => {
  const callbacks = { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined };

  test("a streamed book from another origin is refused before the engine is touched", async () => {
    const { engine, created, opened } = fakeEngine({ now: { value: 0 } });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, callbacks);
    await expect(session.open({ directory: "https://elsewhere.example/sub/read/8/assets/a/read_along/resources/" }, null, { ink: "#000", surface: "#fff" })).rejects.toThrow("The book must come from this server.");
    await expect(session.open({ directory: "//elsewhere.example/resources/" }, null, { ink: "#000", surface: "#fff" })).rejects.toThrow("The book must come from this server.");
    expect(created).toEqual([]);
    expect(opened).toEqual([]);
    await session.open({ directory: "/sub/read/8/assets/a/read_along/resources/" }, null, { ink: "#000", surface: "#fff" });
    expect(created).toHaveLength(1);
    expect(opened).toHaveLength(1);
    session.destroy();
  });

  test("closing the book revokes every blob URL it made, once, and leaves other URLs alone", async () => {
    const { engine, book } = fakeEngine({ now: { value: 0 } });
    const destroyed: string[] = [];
    Object.assign(book, {
      destroy: () => destroyed.push("book"),
      resources: { replacementUrls: ["blob:http://shelf.test/one", "http://shelf.test/plain.png", "blob:http://shelf.test/two"] },
      archive: { urlCache: { a: "blob:http://shelf.test/two", b: "blob:http://shelf.test/three", c: "data:image/png;base64,AA" } },
    });
    const revoked: string[] = [];
    const original = URL.revokeObjectURL;
    URL.revokeObjectURL = (url: string) => {
      revoked.push(url);
      destroyed.push("blob");
    };
    try {
      const session = new EpubSession(engine, document.createElement("div"), ASSET, callbacks);
      await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" });
      session.destroy();
      expect(revoked).toEqual(["blob:http://shelf.test/one", "blob:http://shelf.test/two", "blob:http://shelf.test/three"]);
      expect(destroyed).toEqual(["blob", "blob", "blob", "book"]);
      session.destroy();
      expect(revoked).toHaveLength(3);
    } finally {
      URL.revokeObjectURL = original;
    }
  });
});

describe("the reader's typography reaches the book's own paragraphs", () => {
  test("a chosen font and spacing win over the book's paragraph styles, while code keeps its own font", () => {
    const outrank = ":not(#shelfarr-reader):not(#shelfarr-choice)";
    expect(typographyCss({ font: "sans" })).toBe(`body *${outrank} { line-height: inherit !important; }\nbody :not(pre, code, kbd, samp, tt)${outrank} { font-family: inherit !important; }`);
    expect(typographyCss({ font: "publisher" })).toBe(`body *${outrank} { line-height: inherit !important; }`);
  });

  test("each page of the book holds one typography sheet that a new choice replaces", async () => {
    const page = new DOMParser().parseFromString("<html><head></head><body><p>Text</p></body></html>", "text/html");
    applyTypographyStyle(page, typographyCss({ font: "serif" }));
    applyTypographyStyle(page, typographyCss({ font: "publisher" }));
    expect([...page.querySelectorAll("style")].map((node) => [node.id, node.textContent])).toEqual([["shelfarr-typography", typographyCss({ font: "publisher" })]]);

    const book = new DOMParser().parseFromString("<html><head></head><body><p>Text</p></body></html>", "text/html");
    const contents = { document: book, window: { frameElement: null }, sectionIndex: 0 };
    const { engine, hooks } = fakeEngine({ now: { value: 0 }, contents: () => [contents] });
    const session = new EpubSession(engine, document.createElement("div"), ASSET, { position: () => undefined, moved: () => undefined, key: () => undefined, failed: () => undefined });
    await session.open(new ArrayBuffer(1), null, { ink: "#000", surface: "#fff" }, { fontSize: 100, font: "publisher", spacing: "compact" });
    hooks.forEach((hook) => hook(contents));
    expect(book.getElementById("shelfarr-typography")?.textContent).toBe(typographyCss({ font: "publisher" }));
    await session.changeTypography({ font: "sans" });
    expect(book.getElementById("shelfarr-typography")?.textContent).toContain("font-family: inherit !important");
    expect(book.querySelectorAll("style#shelfarr-typography")).toHaveLength(1);
    session.destroy();
  });
});

describe("pictures in a book keep their shape", () => {
  test("images shrink to the page without being stretched, whatever the theme", () => {
    for (const colors of [{ ink: "#211c16", surface: "#fffdf9" }, { ink: "#ece3d4", surface: "#1b1713", highlight: "#3d261c" }]) {
      const rules = themeRules(colors);
      expect(rules["img"]).toEqual({ "max-width": "100% !important", height: "auto !important", "object-fit": "contain !important" });
      expect(rules["svg"]).toEqual({ "max-width": "100% !important" });
      expect(rules["body"]).toEqual({ color: `${colors.ink} !important`, background: `${colors.surface} !important` });
      expect(rules["body"]?.["font-family"]).toBeUndefined();
    }
  });

  test("a cover drawn to fill its box keeps its proportions, and other drawings are left alone", () => {
    const page = new DOMParser().parseFromString(
      '<html><body><svg id="cover" preserveAspectRatio="none" viewBox="0 0 600 900"><image id="art" preserveAspectRatio=" NONE " width="600" height="900" href="cover.jpg"></image></svg><svg id="chart" preserveAspectRatio="xMinYMin slice"></svg><svg id="plain"></svg></body></html>',
      "text/html",
    );
    keepImageShapes(page);
    expect(["cover", "art", "chart", "plain"].map((id) => page.getElementById(id)?.getAttribute("preserveAspectRatio") ?? null)).toEqual(["xMidYMid meet", "xMidYMid meet", "xMinYMin slice", null]);
  });
});
