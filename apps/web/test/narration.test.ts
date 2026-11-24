import { describe, expect, test } from "bun:test";
import { AccountGuard } from "../src/api/account-guard";
import type { ProgressPlace, StoredProgress } from "../src/contract";
import type { EpubSession } from "../src/reader/epub";
import { NARRATED_CLASS } from "../src/reader/epub";
import { ReaderFailure } from "../src/reader/media";
import { describeNarration, FOLLOW_PREFERENCE, loadManifest, narratedSummary, narrationNote, NarrationSession, NarrationUnavailable, type PairedAudiobook } from "../src/reader/narration";
import type { ProgressSession } from "../src/reader/progress";
import { readAlong, type PreparedManifest } from "../src/reader/shared";

const ASSET = "a".repeat(64);
const AUDIO = "d".repeat(64);
const GENERATION = "c".repeat(64);
const BASE = "/preview/api/v1/accounts/42/library/8/assets/aaaa/read_along";
const ONE = "OEBPS/chapter1.xhtml";
const TWO = "OEBPS/chapter2.xhtml";
const settle = () => new Promise((resolve) => setTimeout(resolve, 10));

function manifest(source: "media_overlay" | "imported" = "media_overlay") {
  const track = source === "imported" ? { kind: "publication_asset", asset_id: AUDIO, url: `${BASE}/audio/${AUDIO}` } : { kind: "epub_resource", href: "OEBPS/audio/narration.mp3", url: `${BASE}/resources/OEBPS/audio/narration.mp3` };
  return {
    version: 1,
    generation: GENERATION,
    source,
    ebook_asset_id: ASSET,
    package_path: "OEBPS/content.opf",
    text: [{ href: ONE }, { href: TWO }],
    audio: [track],
    cue_fields: ["text", "fragment", "audio", "begin_ms", "end_ms"],
    cues: [
      [0, "c0", 0, 500, 1800],
      [0, "c1", 0, 2000, 3800],
      [1, "c2", 0, 4000, 5800],
    ],
    coverage: { complete: true, text_sections: 2, aligned_sections: 2 },
    resources: [],
    resources_bytes: 100,
    resources_url: `${BASE}/resources/`,
  };
}

class FakeAudio extends EventTarget {
  currentTime = 0;
  duration = 16;
  paused = true;
  ended = false;
  playbackRate = 1;
  defaultPlaybackRate = 1;
  src = "";
  stalled = false;
  failing = false;
  loads = 0;
  load() {
    this.loads += 1;
    if (this.failing) queueMicrotask(() => this.dispatchEvent(new Event("error")));
    else if (!this.stalled) queueMicrotask(() => this.deliver());
  }
  deliver() {
    this.dispatchEvent(new Event("loadedmetadata"));
  }
  async play() {
    this.paused = false;
    this.dispatchEvent(new Event("play"));
  }
  pause() {
    if (this.paused) return;
    this.paused = true;
    this.dispatchEvent(new Event("pause"));
  }
  at(seconds: number) {
    this.currentTime = seconds;
    this.dispatchEvent(new Event("timeupdate"));
  }
  getAttribute(name: string) {
    return name === "src" ? this.src : null;
  }
  removeAttribute() {
    this.src = "";
  }
}

class FakeText {
  readonly elements = new Map<string, HTMLElement>();
  readonly followed: string[] = [];
  firstCue = 0;
  constructor() {
    for (const [href, id] of [[ONE, "c0"], [ONE, "c1"], [TWO, "c2"]] as const) {
      const element = document.createElement("p");
      element.id = id;
      this.elements.set(`${href}#${id}`, element);
    }
  }
  elementFor(href: string, fragment: string) {
    return this.elements.get(`${href}#${fragment}`) ?? null;
  }
  elementCfi(_href: string, element: Element) {
    return `epubcfi(/6/2!/4[${element.id}])`;
  }
  totalProgression(href: string) {
    return href === TWO ? 0.5 : 0;
  }
  follow(href: string, fragment: string, still: () => boolean) {
    if (still()) this.followed.push(`${href}#${fragment}`);
    return Promise.resolve();
  }
  firstCueInView() {
    return this.firstCue;
  }
  forgetMoves() {
    return undefined;
  }
  highlighted() {
    return [...this.elements.values()].filter((element) => element.classList.contains(NARRATED_CLASS)).map((element) => element.id);
  }
}

class FakePaired {
  readonly records: [ProgressPlace, number, string | undefined][] = [];
  readonly drains: number[] = [];
  flushes = 0;
  record(place: ProgressPlace, at: number, observedAt?: string) {
    this.records.push([place, at, observedAt]);
  }
  drain(waitMs: number) {
    this.drains.push(waitMs);
    return Promise.resolve();
  }
  flush() {
    this.flushes += 1;
  }
  subscribe() {
    return () => undefined;
  }
  getState() {
    return { kind: "idle" };
  }
}

function setup(options: { source?: "media_overlay" | "imported"; paired?: Omit<PairedAudiobook, "session"> & { session: FakePaired }; storage?: Map<string, string> } = {}) {
  const prepared: PreparedManifest = readAlong.prepareManifest(manifest(options.source), { assetId: ASSET, generation: GENERATION });
  const audio = new FakeAudio();
  const text = new FakeText();
  const records: [ProgressPlace, number][] = [];
  let flushes = 0;
  let clock = Date.parse("2026-11-24T10:00:00.000Z");
  const storage = options.storage ?? new Map<string, string>();
  const session = new NarrationSession({
    prepared,
    audio: audio as unknown as HTMLAudioElement,
    text: text as unknown as EpubSession,
    assetId: ASSET,
    record: (place, at) => {
      records.push([place, at]);
      return new Date(at).toISOString();
    },
    flush: () => {
      flushes += 1;
    },
    paired: options.paired ? { ...options.paired, session: options.paired.session as unknown as ProgressSession } : null,
    storage: { getItem: (key) => storage.get(key) ?? null, setItem: (key, value) => void storage.set(key, value) },
    now: () => clock,
  });
  return { prepared, audio, text, records, session, storage, flushes: () => flushes, tick: (ms: number) => (clock += ms) };
}

const heardAt = (fragment: string, href: string, offset: number, total: number) => ({
  asset_id: ASSET,
  locator: { href, type: "application/xhtml+xml", locations: { fragments: [fragment], cfi: `epubcfi(/6/2!/4[${fragment}])`, totalProgression: total, readAlong: { generation: GENERATION, audio: 0, offset_ms: offset } } },
});

describe("read-along in the warm reader", () => {
  test("listening saves the reached cue's element with the exact narration offset, highlights only the cue heard and saves at once on pause", async () => {
    const { audio, text, records, session, flushes } = setup();
    await session.toggle();
    await settle();
    expect(session.getState().state).toBe("playing");
    expect(records.map(([place]) => place)).toEqual([heardAt("c0", ONE, 500, 0)]);
    expect(text.highlighted()).toEqual(["c0"]);

    audio.at(1.9);
    expect(text.highlighted()).toEqual([]);
    audio.at(4.5);
    expect(text.highlighted()).toEqual(["c2"]);
    expect(text.followed).toEqual([`${TWO}#c2`]);
    expect(records).toHaveLength(1);

    audio.pause();
    expect(records.map(([place]) => place)).toEqual([heardAt("c0", ONE, 500, 0), heardAt("c2", TWO, 4500, 0.5)]);
    expect(flushes()).toBeGreaterThan(0);
    expect(session.getState()).toMatchObject({ state: "paused", started: true });
    session.close();
  });

  test("restoring a read-along place prepares the narration without saving, and the genuine resume rewinds five seconds once", async () => {
    const { audio, records, session, flushes } = setup();
    await session.place(heardAt("c2", TWO, 4500, 0.5).locator, "2026-11-24T09:00:00.000Z");
    await settle();
    expect(audio.currentTime).toBe(4.5);
    expect(records).toEqual([]);
    expect(flushes()).toBe(0);
    await session.toggle();
    expect(audio.currentTime).toBe(0);
    expect(records).toEqual([]);
    session.close();
  });

  test("a page read while paused makes the next Play start with the narration on that page, saved at once", async () => {
    const { audio, text, records, session } = setup();
    await session.place(heardAt("c0", ONE, 600, 0).locator, null);
    await settle();
    session.readOn();
    text.firstCue = 2;
    await session.toggle();
    await settle();
    expect(audio.currentTime).toBe(4);
    expect(records.map(([place]) => place)).toEqual([heardAt("c2", TWO, 4000, 0.5)]);
    session.close();
  });

  test("turning pages while narration plays is browsing: following stops until Back to the narration, and nothing anchors layout on the heard cue", async () => {
    const { audio, text, session } = setup();
    await session.toggle();
    await settle();
    audio.at(2.5);
    expect(text.followed).toEqual([`${ONE}#c1`]);
    expect(session.heardAnchor()).toBe("epubcfi(/6/2!/4[c1])");
    session.browsing();
    expect(session.getState().suspended).toBe(true);
    expect(session.heardAnchor()).toBeNull();
    audio.at(4.5);
    expect(text.followed).toEqual([`${ONE}#c1`]);
    session.returnToNarration();
    expect(text.followed).toEqual([`${ONE}#c1`, `${TWO}#c2`]);
    expect(session.getState().suspended).toBe(false);
    session.close();
  });

  test("choosing another place while narration plays pauses it without saving the narration over that place", async () => {
    const { audio, records, session } = setup();
    await session.toggle();
    await settle();
    audio.at(4.5);
    const saved = records.length;
    session.holdForPlace();
    expect(audio.paused).toBe(true);
    expect(records).toHaveLength(saved);
    await session.place({ href: ONE, type: "application/xhtml+xml", locations: { fragments: ["c1"] } }, null);
    await settle();
    expect(audio.currentTime).toBe(2);
    expect(records).toHaveLength(saved);
    session.close();
  });

  test("Follow the text off is remembered with the classic reader's preference and stops page-follow", async () => {
    const storage = new Map<string, string>([[FOLLOW_PREFERENCE, "off"]]);
    const { audio, text, session } = setup({ storage });
    expect(session.getState().follow).toBe(false);
    await session.toggle();
    await settle();
    audio.at(2.5);
    expect(text.followed).toEqual([]);
    session.setFollow(true);
    expect(storage.get(FOLLOW_PREFERENCE)).toBe("on");
    expect(text.followed).toEqual([`${ONE}#c1`]);
    session.close();
  });

  test("an imported alignment saves the audiobook's own place with the same time, and only offers a later audiobook place", async () => {
    const paired = new FakePaired();
    const later: StoredProgress = { asset_id: AUDIO, locator: null, position_seconds: 4.5, version: 3, observed_at: "2026-11-24T09:30:00.000Z", updated_at: "2026-11-24T09:30:01.000Z", client_mutation_id: "x" };
    const { audio, text, records, session } = setup({ source: "imported", paired: { id: "9", title: "The Narrated Garden (audio)", progress: later, session: paired } });
    await session.place(heardAt("c0", ONE, 600, 0).locator, "2026-11-24T09:00:00.000Z");
    await settle();
    expect(session.getState().offer).toBe(true);
    expect(records).toEqual([]);
    expect(paired.records).toEqual([]);
    await session.useOffer();
    await settle();
    expect(audio.currentTime).toBe(4.5);
    expect(text.followed).toEqual([`${TWO}#c2`]);
    expect(records).toEqual([]);

    await session.toggle();
    await settle();
    audio.at(5);
    audio.pause();
    const [ebook, at] = records.at(-1) ?? [];
    expect(ebook).toEqual(heardAt("c2", TWO, 5000, 0.5));
    expect(paired.records.at(-1)).toEqual([{ asset_id: AUDIO, position_seconds: 5 }, at as number, new Date(at as number).toISOString()]);
    session.close();
  });

  test("Play pressed while the narration is still loading never starts or saves it once another place is chosen", async () => {
    const { audio, records, session } = setup();
    audio.stalled = true;
    const play = session.toggle();
    await settle();
    const shown: string[] = [];
    const chosen = session.place(heardAt("c2", TWO, 4500, 0.5).locator, null, async () => void shown.push("text"));
    audio.deliver();
    await settle();
    audio.deliver();
    await play;
    expect(await chosen).toBe(true);
    expect(shown).toEqual(["text"]);
    expect(audio.paused).toBe(true);
    expect(audio.currentTime).toBe(4.5);
    expect(records).toEqual([]);
    session.close();
  });

  test("Play waits for a chosen place that is still being shown, then resumes from it", async () => {
    const { audio, records, session } = setup();
    let release: () => void = () => undefined;
    const shown = new Promise<void>((resolve) => {
      release = resolve;
    });
    void session.place(heardAt("c2", TWO, 4500, 0.5).locator, null, () => shown);
    const play = session.toggle();
    await settle();
    expect(audio.paused).toBe(true);
    release();
    await play;
    await settle();
    expect(audio.paused).toBe(false);
    expect(audio.currentTime).toBe(0);
    expect(records).toEqual([]);
    session.close();
  });

  test("a chosen place that fails to show keeps narration paused, and the next Play tries it again before playing", async () => {
    const { audio, session } = setup();
    let attempts = 0;
    const show = async () => {
      attempts += 1;
      if (attempts === 1) throw new Error("section failed");
    };
    expect(await session.place(heardAt("c2", TWO, 4500, 0.5).locator, null, show)).toBe(false);
    expect(audio.src).toBe("");
    await session.toggle();
    await settle();
    expect(attempts).toBe(2);
    expect(audio.currentTime).toBe(0);
    expect(audio.paused).toBe(false);
    session.close();
  });

  test("after listening, another device's ordinary reading place makes the next Play start with the narration on that page", async () => {
    const { audio, text, session } = setup();
    await session.toggle();
    await settle();
    audio.at(4.5);
    session.holdForPlace();
    await session.place({ href: ONE, type: "application/xhtml+xml", locations: { cfi: "epubcfi(/6/2!/4/4/1:0)", progression: 0.4 } }, null, async () => undefined);
    text.firstCue = 1;
    await session.toggle();
    await settle();
    expect(audio.currentTime).toBe(2);
    session.close();
  });

  test("a place chosen while an earlier choice is still showing replaces it without waiting for the earlier narration", async () => {
    const { audio, session } = setup();
    audio.stalled = true;
    let release: () => void = () => undefined;
    const first = session.place(heardAt("c2", TWO, 4500, 0.5).locator, null, () => new Promise<void>((resolve) => (release = resolve)));
    await settle();
    const shown: string[] = [];
    const second = session.place({ href: ONE, type: "application/xhtml+xml", locations: { cfi: "epubcfi(/6/2!/4/4/1:0)" } }, null, async () => void shown.push("second"));
    release();
    const stalled = new Promise((resolve) => setTimeout(() => resolve("still waiting"), 300));
    expect(await Promise.race([second, stalled])).toBe(true);
    expect(await first).toBe(false);
    expect(shown).toEqual(["second"]);
    expect(audio.loads).toBe(0);
    session.close();
  });

  test("a chosen narration place whose audio fails to load stays chosen, and the next Play resumes from it", async () => {
    const { audio, text, records, session } = setup();
    session.readOn();
    audio.failing = true;
    expect(await session.place(heardAt("c2", TWO, 4500, 0.5).locator, null, async () => undefined)).toBe(false);
    expect(records).toEqual([]);
    audio.failing = false;
    text.firstCue = 0;
    await session.toggle();
    await settle();
    expect(audio.currentTime).toBe(0);
    expect(audio.paused).toBe(false);
    expect(records).toEqual([]);
    audio.at(5.2);
    audio.pause();
    expect(records.map(([place]) => place)).toEqual([heardAt("c2", TWO, 5200, 0.5)]);
    session.close();
  });

  test("going back while Play is still loading keeps the narration from starting after the places were saved", async () => {
    const paired = new FakePaired();
    const { audio, records, session } = setup({ source: "imported", paired: { id: "9", title: "Spoken", progress: null, session: paired } });
    audio.stalled = true;
    const play = session.toggle();
    await settle();
    await session.depart(4000);
    audio.deliver();
    await play;
    await settle();
    expect(audio.paused).toBe(true);
    expect(records).toEqual([]);
    expect(paired.records).toEqual([]);
    session.close();
  });

  test("going back while Play waits for a chosen place keeps the narration from starting", async () => {
    const { audio, records, session } = setup();
    let release: () => void = () => undefined;
    void session.place(heardAt("c2", TWO, 4500, 0.5).locator, null, () => new Promise<void>((resolve) => (release = resolve)));
    const play = session.toggle();
    await settle();
    const departed = session.depart(4000);
    release();
    await play;
    await departed;
    await settle();
    expect(audio.paused).toBe(true);
    expect(audio.loads).toBe(0);
    expect(records).toEqual([]);
    session.close();
  });

  test("a page read while a chosen place's narration is still loading wins: the next Play starts on that page", async () => {
    const { audio, text, records, session } = setup();
    audio.stalled = true;
    const chosen = session.place(heardAt("c2", TWO, 4500, 0.5).locator, null, async () => undefined);
    await settle();
    session.readOn();
    text.firstCue = 1;
    audio.stalled = false;
    audio.deliver();
    expect(await chosen).toBe(false);
    await session.toggle();
    await settle();
    expect(audio.currentTime).toBe(2);
    expect(records.map(([place]) => place)).toEqual([heardAt("c1", ONE, 2000, 0)]);
    session.close();
  });

  test("a narration held for another place saves nothing when the reader closes", async () => {
    const { audio, records, session } = setup();
    await session.toggle();
    await settle();
    audio.at(4.5);
    const saved = records.length;
    session.holdForPlace();
    session.close();
    expect(records).toHaveLength(saved);
  });

  test("going back settles the narration heard and waits for the audiobook's place too", async () => {
    const paired = new FakePaired();
    const { audio, records, session } = setup({ source: "imported", paired: { id: "9", title: "Spoken", progress: null, session: paired } });
    await session.toggle();
    await settle();
    audio.at(4.5);
    await session.depart(4000);
    expect(audio.paused).toBe(true);
    expect(records.at(-1)?.[0]).toEqual(heardAt("c2", TWO, 4500, 0.5));
    expect(paired.records.at(-1)?.[0]).toEqual({ asset_id: AUDIO, position_seconds: 4.5 });
    expect(paired.drains).toEqual([4000]);
    session.close();
  });

  test("a manifest refused because the session ended locks the reader instead of reading on without narration", async () => {
    const guard = new AccountGuard("42");
    const summary = { manifest_url: BASE, generation: GENERATION };
    const refused = async () => new Response(JSON.stringify({ error: "signed_out" }), { status: 401, headers: { "Content-Type": "application/json" } });
    expect(loadManifest(summary, ASSET, guard, new AbortController().signal, refused)).rejects.toBeInstanceOf(ReaderFailure);
    await settle();
    expect(guard.isActive()).toBe(false);
    const missing = async () => new Response(JSON.stringify({ error: "read_along_stale" }), { status: 409, headers: { "Content-Type": "application/json" } });
    expect(loadManifest(summary, ASSET, new AccountGuard("42"), new AbortController().signal, missing)).rejects.toBeInstanceOf(NarrationUnavailable);
  });

  test("the reader names the narration, its coverage and why read-along is not offered", () => {
    const { prepared } = setup();
    expect(describeNarration(prepared, null)).toBe("Narration from this book. Narration covers all 2 sections.");
    const summary = { status: "available", generation: GENERATION, manifest_url: `${BASE}`, text_bytes: 2048 };
    expect(narratedSummary(summary)).toEqual(summary);
    expect(narratedSummary({ ...summary, text_bytes: 40 * 1024 * 1024 })).toBeNull();
    expect(narrationNote({ ...summary, text_bytes: 40 * 1024 * 1024 })).toBe("This book's narration is aligned, but its text and images exceed the web reader's 32 MiB limit. Use a native Shelfarr app to read along.");
    expect(narrationNote({ status: "stale", reason: "The files changed." })).toBe("The files changed. Reading works as usual.");
    expect(narrationNote({ status: "unaligned", audiobook: { id: "9", title: "Spoken" } })).toBe("“Spoken” isn't aligned with this text, so read-along isn't available. You can listen to it on its own.");
    expect(narrationNote({ status: "unaligned" })).toBeNull();
    expect(narrationNote(summary)).toBeNull();
  });
});
