import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import type { ProgressPlace, ReaderPublication } from "../src/contract";
import { AudioPlayer } from "../src/reader/AudioPlayer";
import { ReaderFrame } from "../src/reader/ReaderFrame";
import { SleepTimer, type ListeningPlace, type SleepClock } from "../src/reader/sleep";
import { createServices, ServicesProvider } from "../src/services";
import { boot } from "./helpers";

const ONE = "a".repeat(64);
const TWO = "b".repeat(64);
const track = (id: string, filename: string, position: number, extra: object = {}) => ({ id, filename, format: "m4a", media_type: "audio/mp4", size_bytes: 10, position, url: `/sub/preview/api/v1/accounts/12/library/8/assets/${id}`, ...extra });
const chaptered = { audio_timeline: { duration_seconds: 3600, chapters: [{ title: "Opening", start_seconds: 0, end_seconds: 600 }, { title: "Middle", start_seconds: 600, end_seconds: 1500 }, { title: "The Storm", start_seconds: 1500, end_seconds: 3600 }] } };

function publication(overrides: Partial<ReaderPublication> = {}): ReaderPublication {
  return { id: "8", title: "Extreme Ownership", author: "Jocko Willink", book_type: "audiobook", content_kind: "book", reading_status: "in_progress", assets: [track(ONE, "Jocko Willink - Extreme Ownership.m4a", 0, chaptered)], other_formats: [], progress: null, ...overrides };
}

class FakeClock implements SleepClock {
  time = 0;
  private ticks = new Set<() => void>();
  private waits = new Set<{ at: number; done: () => void }>();
  now = () => this.time;
  every = (_ms: number, tick: () => void) => {
    this.ticks.add(tick);
    return () => {
      this.ticks.delete(tick);
    };
  };
  after = (ms: number, done: () => void) => {
    const wait = { at: this.time + ms, done };
    this.waits.add(wait);
    return () => {
      this.waits.delete(wait);
    };
  };
  advance(ms: number) {
    this.time += ms;
    for (const tick of [...this.ticks]) tick();
    for (const wait of [...this.waits]) {
      if (wait.at > this.time) continue;
      this.waits.delete(wait);
      wait.done();
    }
  }
  get running() {
    return this.ticks.size;
  }
  get waiting() {
    return this.waits.size;
  }
}

const place = (track: number, position: number, extra: Partial<ListeningPlace> = {}): ListeningPlace => ({ track, position, duration: 3600, rate: 1, playing: true, buffering: false, finished: false, ...extra });

let restoreMedia: () => void = () => undefined;

function mediaLengths(lengths: Record<string, number>): () => void {
  const prototype = window.HTMLMediaElement.prototype;
  const load = prototype.load;
  const duration = Object.getOwnPropertyDescriptor(prototype, "duration");
  Object.defineProperty(prototype, "duration", { configurable: true, get: function (this: HTMLMediaElement) { return lengths[this.getAttribute("src") ?? ""] ?? Number.NaN; } });
  prototype.load = function (this: HTMLMediaElement) {
    queueMicrotask(() => this.dispatchEvent(new Event("loadedmetadata")));
  };
  return () => {
    prototype.load = load;
    if (duration) Object.defineProperty(prototype, "duration", duration);
  };
}

beforeEach(() => {
  restoreMedia = mediaLengths({ [track(ONE, "", 0).url]: 3600, [track(TWO, "", 1).url]: 1800 });
});

afterEach(() => restoreMedia());

function renderPlayer(value: ReaderPublication, clock = new FakeClock()) {
  const recorded: ProgressPlace[] = [];
  const services = createServices({ boot, csrfToken: () => "token", fetcher: (async () => new Response(null, { status: 404 })) as unknown as typeof fetch });
  render(
    <ServicesProvider services={services}>
      <ReaderFrame id="8" title={value.title} author={value.author} kind="Listening" layout="listening" footer={<p className="save-status">Your place is saved to your account.</p>}>
        <AudioPlayer publication={value} record={(place) => recorded.push(place)} flush={() => undefined} registerPlace={() => undefined} registerLeave={() => undefined} clock={clock} />
      </ReaderFrame>
    </ServicesProvider>,
  );
  return { clock, recorded };
}

const audio = () => document.querySelector("audio") as HTMLAudioElement;

async function ready() {
  const slider = (await screen.findByRole("slider", { name: /Position in this/ })) as HTMLInputElement;
  await waitFor(() => expect(slider.disabled).toBe(false));
  return slider;
}

describe("the audiobook player layout", () => {
  test("shows the cover beside the title and author, and a typographic cover when the image can't load", async () => {
    renderPlayer(publication({ cover_url: "https://covers.example.test/ownership.jpg", cover_style: "plum" }));
    await ready();
    const deck = document.querySelector(".player-heading") as HTMLElement;
    expect(within(deck).getByRole("heading", { level: 1, name: "Extreme Ownership" })).toBeTruthy();
    expect(within(deck).getByText("Jocko Willink", { selector: ".player-author" })).toBeTruthy();
    const image = deck.querySelector(".player-art img") as HTMLImageElement;
    expect([image.getAttribute("src"), image.getAttribute("referrerpolicy")]).toEqual(["https://covers.example.test/ownership.jpg", "no-referrer"]);
    fireEvent.error(image);
    expect(deck.querySelector(".player-art img")).toBeNull();
    expect(deck.querySelector(".player-art .cover--plum[data-fallback='true'] .cover-title")?.textContent).toBe("Extreme Ownership");
    expect(screen.getAllByRole("heading", { level: 1 })).toHaveLength(1);
  });

  test("a book without a cover shows its typographic cover in a style chosen from the book", async () => {
    renderPlayer(publication());
    await ready();
    expect(document.querySelector(".player-art img")).toBeNull();
    expect(document.querySelector(".player-art .cover[data-fallback='true']")?.className).toMatch(/cover--(clay|moss|slate|oat|plum|stone)/);
  });

  test("a single-track audiobook hides the file name and every track control, and keeps the chapter controls", async () => {
    renderPlayer(publication());
    await ready();
    expect(screen.queryByText(/\.m4a/)).toBeNull();
    expect(screen.queryByText(/Track 1 of 1/)).toBeNull();
    expect(screen.queryByRole("button", { name: /track/i })).toBeNull();
    expect(screen.queryByRole("combobox")).toBeNull();
    expect(screen.queryByRole("list", { name: "Tracks" })).toBeNull();
    expect(document.querySelector(".player-chapter")?.textContent).toBe("Opening");
    expect(screen.getByRole("button", { name: "Previous chapter" })).toBeTruthy();
    expect(screen.getByRole("heading", { level: 2, name: "Chapters (3)" })).toBeTruthy();
    expect(screen.getAllByText("Paused").map((label) => label.className)).toEqual(["sr-only"]);
  });

  test("one track without chapters keeps only skipping, with no chapter or track steps", async () => {
    renderPlayer(publication({ assets: [track(ONE, "Book.m4a", 0)] }));
    await ready();
    expect(screen.queryByRole("button", { name: /Previous|Next/ })).toBeNull();
    expect(screen.queryByRole("button", { name: "Chapters" })).toBeNull();
    expect(document.querySelector(".player-side")).toBeNull();
    expect(document.querySelector(".player-overall")).toBeNull();
    expect(document.querySelector(".player-times")?.textContent).toBe("0:00-1:00:00");
  });

  test("the save status sits in the player instead of a separate footer", async () => {
    renderPlayer(publication());
    await ready();
    expect(within(document.querySelector(".player-deck") as HTMLElement).getByText("Your place is saved to your account.")).toBeTruthy();
    expect(document.querySelector(".reader-footer")).toBeNull();
  });
});

describe("the audiobook player controls", () => {
  test("previous and next move between chapters, and previous restarts a chapter that has played for a while", async () => {
    renderPlayer(publication({ progress: { asset_id: ONE, locator: null, position_seconds: 700, version: 1, observed_at: null, updated_at: "2026-11-30T11:00:01.000Z", client_mutation_id: "m" } }));
    await ready();
    await waitFor(() => expect(audio().currentTime).toBe(700));
    fireEvent.click(screen.getByRole("button", { name: "Previous chapter" }));
    expect(audio().currentTime).toBe(600);
    fireEvent.click(screen.getByRole("button", { name: "Previous chapter" }));
    expect(audio().currentTime).toBe(0);
    fireEvent.click(screen.getByRole("button", { name: "Next chapter" }));
    expect(audio().currentTime).toBe(600);
    fireEvent.click(screen.getByRole("button", { name: "Next chapter" }));
    expect(audio().currentTime).toBe(1500);
    expect((screen.getByRole("button", { name: "Next chapter" }) as HTMLButtonElement).disabled).toBe(true);
  });

  test("the speed choice changes playback and shows on its button", async () => {
    renderPlayer(publication());
    await ready();
    const play = screen.getByRole("button", { name: "Play" });
    expect(play.getAttribute("title")).toBe("Play");
    const speed = screen.getByRole("button", { name: "Playback speed, 1.0×" });
    expect(speed.getAttribute("title")).toBe("Speed, 1.0×");
    fireEvent.click(speed);
    const panel = screen.getByRole("dialog", { name: "Playback speed" });
    expect(within(panel).getAllByRole("button").map((choice) => choice.textContent)).toEqual(["0.75×", "1.0×", "1.25×", "1.5×", "1.75×", "2.0×", "2.5×"]);
    fireEvent.click(within(panel).getByRole("button", { name: "1.5×" }));
    expect([audio().playbackRate, panel.hidden]).toEqual([1.5, true]);
    expect(screen.getByRole("button", { name: "Playback speed, 1.5×" }).getAttribute("title")).toBe("Speed, 1.5×");
    await act(async () => fireEvent.click(play));
    expect(screen.getByRole("button", { name: "Pause" }).getAttribute("title")).toBe("Pause");
  });

  test("an open popover clamps its horizontal shift inside the viewport on open and resize", async () => {
    renderPlayer(publication());
    await ready();
    const originalWidth = window.innerWidth;
    const speed = screen.getByRole("button", { name: "Playback speed, 1.0×" });
    const panel = document.getElementById(speed.getAttribute("aria-controls") ?? "") as HTMLElement;
    let measured = { left: -135, width: 660 };
    const measure = () => ({ left: measured.left, width: measured.width, right: measured.left + measured.width, top: 0, bottom: 200, height: 200, x: measured.left, y: 0, toJSON: () => ({}) });
    const restoreRect = panel.getBoundingClientRect;
    panel.getBoundingClientRect = measure as typeof panel.getBoundingClientRect;
    Object.defineProperty(window, "innerWidth", { configurable: true, value: 720 });
    try {
      fireEvent.click(speed);
      expect(panel.style.getPropertyValue("--popover-shift")).toBe("143px");
      measured = { left: 400, width: 400 };
      fireEvent(window, new Event("resize"));
      expect(panel.style.getPropertyValue("--popover-shift")).toBe("-88px");
      measured = { left: 100, width: 268 };
      fireEvent(window, new Event("resize"));
      expect(panel.style.getPropertyValue("--popover-shift")).toBe("");
      measured = { left: 0, width: 0 };
      fireEvent(window, new Event("resize"));
      expect(panel.style.getPropertyValue("--popover-shift")).toBe("");
      fireEvent.keyDown(document, { key: "Escape" });
      expect(panel.style.getPropertyValue("--popover-shift")).toBe("");
    } finally {
      panel.getBoundingClientRect = restoreRect;
      Object.defineProperty(window, "innerWidth", { configurable: true, value: originalWidth });
    }
  });

  test("the sleep timer counts down on its button and pauses playback when it ends", async () => {
    const { clock } = renderPlayer(publication());
    await ready();
    await act(async () => fireEvent.click(screen.getByRole("button", { name: "Play" })));
    expect(audio().paused).toBe(false);
    fireEvent.click(screen.getByRole("button", { name: "Sleep timer, off" }));
    const panel = screen.getByRole("dialog", { name: "Sleep timer" });
    expect(within(panel).getAllByRole("button").map((choice) => choice.textContent)).toEqual(["Off", "5 min", "10 min", "15 min", "30 min", "45 min", "60 min", "End of chapter"]);
    fireEvent.click(within(panel).getByRole("button", { name: "5 min" }));
    expect(screen.getByRole("button", { name: "Sleep timer, 5:00 left" }).getAttribute("class")).toContain("reader-pill--active");
    act(() => clock.advance(61_000));
    expect(document.querySelector(".player-sleep-time")?.textContent).toBe("3:59");
    expect(audio().paused).toBe(false);
    act(() => clock.advance(239_000));
    expect(audio().paused).toBe(true);
    expect(screen.getByRole("button", { name: "Sleep timer, off" })).toBeTruthy();
    expect(clock.running).toBe(0);
  });

  test("a sleep timer can be turned off before it ends", async () => {
    const { clock } = renderPlayer(publication());
    await ready();
    await act(async () => fireEvent.click(screen.getByRole("button", { name: "Play" })));
    fireEvent.click(screen.getByRole("button", { name: "Sleep timer, off" }));
    fireEvent.click(within(screen.getByRole("dialog", { name: "Sleep timer" })).getByRole("button", { name: "10 min" }));
    fireEvent.click(screen.getByRole("button", { name: "Sleep timer, 10:00 left" }));
    fireEvent.click(within(screen.getByRole("dialog", { name: "Sleep timer" })).getByRole("button", { name: "Off" }));
    act(() => clock.advance(11 * 60_000));
    expect(audio().paused).toBe(false);
  });

  test("an end-of-chapter sleep timer pauses when playback reaches the end of the chapter", async () => {
    const { clock } = renderPlayer(publication({ progress: { asset_id: ONE, locator: null, position_seconds: 590, version: 1, observed_at: null, updated_at: "2026-11-30T11:00:01.000Z", client_mutation_id: "m" } }));
    await ready();
    await waitFor(() => expect(audio().currentTime).toBe(590));
    await act(async () => fireEvent.click(screen.getByRole("button", { name: "Play" })));
    fireEvent.click(screen.getByRole("button", { name: "Sleep timer, off" }));
    fireEvent.click(within(screen.getByRole("dialog", { name: "Sleep timer" })).getByRole("button", { name: "End of chapter" }));
    expect(screen.getByRole("button", { name: "Sleep timer, until the chapter ends" })).toBeTruthy();
    audio().currentTime = 595;
    act(() => {
      fireEvent(audio(), new Event("timeupdate"));
    });
    expect(audio().paused).toBe(false);
    audio().currentTime = 599.8;
    act(() => {
      fireEvent(audio(), new Event("timeupdate"));
    });
    expect(audio().paused).toBe(false);
    act(() => clock.advance(150));
    expect(audio().paused).toBe(false);
    act(() => clock.advance(60));
    expect(audio().paused).toBe(true);
    expect(screen.getByRole("button", { name: "Sleep timer, off" })).toBeTruthy();
  });

  test("mute and the volume slider change the audio element", async () => {
    renderPlayer(publication());
    await ready();
    const group = screen.getByRole("group", { name: "Volume" });
    fireEvent.click(within(group).getByRole("button", { name: "Mute" }));
    expect(audio().muted).toBe(true);
    expect((within(group).getByRole("slider", { name: "Volume" }) as HTMLInputElement).value).toBe("0");
    fireEvent.click(within(group).getByRole("button", { name: "Unmute" }));
    expect(audio().muted).toBe(false);
    fireEvent.change(within(group).getByRole("slider", { name: "Volume" }), { target: { value: "40" } });
    expect(audio().volume).toBe(0.4);
    expect(within(group).getByRole("slider", { name: "Volume" }).getAttribute("aria-valuetext")).toBe("40%");
  });

  test("space plays and pauses, and the arrow keys skip back 15 and forward 30 seconds", async () => {
    renderPlayer(publication({ progress: { asset_id: ONE, locator: null, position_seconds: 100, version: 1, observed_at: null, updated_at: "2026-11-30T11:00:01.000Z", client_mutation_id: "m" } }));
    await ready();
    await waitFor(() => expect(audio().currentTime).toBe(100));
    await act(async () => fireEvent.keyDown(document.body, { key: " " }));
    expect(audio().paused).toBe(false);
    await act(async () => fireEvent.keyDown(document.body, { key: " " }));
    expect(audio().paused).toBe(true);
    const start = audio().currentTime;
    fireEvent.keyDown(document.body, { key: "ArrowRight" });
    expect(audio().currentTime).toBe(start + 30);
    fireEvent.keyDown(document.body, { key: "ArrowLeft" });
    expect(audio().currentTime).toBe(start + 15);
    fireEvent.keyDown(screen.getByRole("slider", { name: "Volume" }), { key: "ArrowRight" });
    expect(audio().currentTime).toBe(start + 15);
  });

  test("Go to a time stays out of the way until it is asked for", async () => {
    renderPlayer(publication());
    await ready();
    expect(screen.queryByRole("textbox")).toBeNull();
    const trigger = screen.getByRole("button", { name: "Go to a time" });
    fireEvent.click(trigger);
    const field = screen.getByRole("textbox", { name: "Go to a time in this chapter" });
    expect([field.getAttribute("type"), field.getAttribute("inputmode")]).toEqual(["text", null]);
    fireEvent.keyDown(document, { key: "Escape" });
    expect([field.closest("[role='dialog']")?.hasAttribute("hidden"), document.activeElement]).toEqual([true, trigger]);
  });
});

describe("the chapters drawer on a small screen", () => {
  test("opening moves focus into the drawer, and closing it by choice, Close or Escape returns focus to its button", async () => {
    renderPlayer(publication());
    await ready();
    const toggle = screen.getByRole("button", { name: "Chapters" });
    const drawer = document.querySelector(".player-side") as HTMLElement;
    fireEvent.click(toggle);
    expect([toggle.getAttribute("aria-expanded"), drawer.dataset["open"]]).toEqual(["true", "true"]);
    expect(document.activeElement).toBe(within(drawer).getByRole("button", { name: "Close chapters" }));
    fireEvent.keyDown(document.activeElement as HTMLElement, { key: "Escape" });
    expect([toggle.getAttribute("aria-expanded"), drawer.dataset["open"], document.activeElement]).toEqual(["false", undefined, toggle]);

    fireEvent.click(toggle);
    fireEvent.click(within(drawer).getByRole("button", { name: /^The Storm/ }));
    expect(audio().currentTime).toBe(1500);
    expect([drawer.dataset["open"], document.activeElement]).toEqual([undefined, toggle]);

    fireEvent.click(toggle);
    fireEvent.click(within(drawer).getByRole("button", { name: "Close chapters" }));
    expect([drawer.dataset["open"], document.activeElement]).toEqual([undefined, toggle]);

    fireEvent.click(toggle);
    toggle.focus();
    fireEvent.keyDown(toggle, { key: "Escape" });
    expect([toggle.getAttribute("aria-expanded"), drawer.dataset["open"], document.activeElement]).toEqual(["false", undefined, toggle]);
    fireEvent.keyDown(document.body, { key: "Escape" });
    expect(toggle.getAttribute("aria-expanded")).toBe("false");
  });
});

describe("a multi-track audiobook", () => {
  test("shows which track is playing, lists the tracks to choose from and moves between them", async () => {
    renderPlayer(publication({ assets: [track(ONE, "Part 1.m4a", 0), track(TWO, "Part 2.m4a", 1)] }));
    await ready();
    expect(screen.getByText("Track 1 of 2")).toBeTruthy();
    expect(document.querySelector(".player-track-name")?.textContent).toBe("Part 1");
    const list = screen.getByRole("list", { name: "Tracks" });
    expect(within(list).getAllByRole("button").map((choice) => [choice.textContent?.replace(/^\d+/, ""), choice.getAttribute("aria-current")])).toEqual([
      ["Part 1", "true"],
      ["Part 2", null],
    ]);
    expect((screen.getByRole("button", { name: "Next track" }) as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(within(list).getByRole("button", { name: /Part 2/ }));
    await waitFor(() => expect(screen.getByText("Track 2 of 2")).toBeTruthy());
    expect(audio().getAttribute("src")).toBe(track(TWO, "", 1).url);
    await ready();
    expect((screen.getByRole("button", { name: "Next track" }) as HTMLButtonElement).disabled).toBe(true);
  });
});

describe("a sleep timer across tracks", () => {
  test("an end-of-track timer stops at the end of the track instead of starting the next one", async () => {
    renderPlayer(publication({ assets: [track(ONE, "Part 1.m4a", 0), track(TWO, "Part 2.m4a", 1)] }));
    await ready();
    await act(async () => fireEvent.click(screen.getByRole("button", { name: "Play" })));
    fireEvent.click(screen.getByRole("button", { name: "Sleep timer, off" }));
    fireEvent.click(within(screen.getByRole("dialog", { name: "Sleep timer" })).getByRole("button", { name: "End of track" }));
    let resumed = 0;
    audio().addEventListener("play", () => resumed++);
    await act(async () => {
      audio().pause();
      fireEvent(audio(), new Event("ended"));
    });
    await waitFor(() => expect(screen.getByText("Track 2 of 2")).toBeTruthy());
    await ready();
    expect([audio().paused, resumed]).toEqual([true, 0]);
    expect(screen.getByRole("button", { name: "Sleep timer, off" })).toBeTruthy();
    expect(screen.getByRole("button", { name: "Play" })).toBeTruthy();
  });

  test("an end-of-track timer lets the track play to its end, then keeps the next track from starting", async () => {
    renderPlayer(publication({ assets: [track(ONE, "Part 1.m4a", 0), track(TWO, "Part 2.m4a", 1)] }));
    await ready();
    await act(async () => fireEvent.click(screen.getByRole("button", { name: "Play" })));
    fireEvent.click(screen.getByRole("button", { name: "Sleep timer, off" }));
    fireEvent.click(within(screen.getByRole("dialog", { name: "Sleep timer" })).getByRole("button", { name: "End of track" }));
    let resumed = 0;
    audio().addEventListener("play", () => resumed++);
    act(() => {
      audio().currentTime = 3599.8;
      fireEvent(audio(), new Event("timeupdate"));
    });
    expect(audio().paused).toBe(false);
    expect(screen.getByRole("button", { name: "Sleep timer, until the track ends" })).toBeTruthy();
    await act(async () => {
      audio().currentTime = 3600;
      audio().pause();
      fireEvent(audio(), new Event("ended"));
    });
    await waitFor(() => expect(screen.getByText("Track 2 of 2")).toBeTruthy());
    await ready();
    expect([audio().paused, resumed]).toEqual([true, 0]);
    await act(async () => fireEvent.click(screen.getByRole("button", { name: "Play" })));
    expect([audio().paused, resumed]).toEqual([false, 1]);
  });

  test("a timer that runs out while the next track loads keeps it from starting", async () => {
    const { clock } = renderPlayer(publication({ assets: [track(ONE, "Part 1.m4a", 0), track(TWO, "Part 2.m4a", 1)] }));
    await ready();
    await act(async () => fireEvent.click(screen.getByRole("button", { name: "Play" })));
    fireEvent.click(screen.getByRole("button", { name: "Sleep timer, off" }));
    fireEvent.click(within(screen.getByRole("dialog", { name: "Sleep timer" })).getByRole("button", { name: "5 min" }));
    let resumed = 0;
    audio().addEventListener("play", () => resumed++);
    act(() => {
      audio().pause();
      fireEvent(audio(), new Event("ended"));
      clock.advance(5 * 60_000);
    });
    await waitFor(() => expect(screen.getByText("Track 2 of 2")).toBeTruthy());
    await ready();
    expect([audio().paused, resumed]).toEqual([true, 0]);
  });
});

describe("the sleep timer", () => {
  test("counts whole seconds from a monotonic clock and stops ticking once it ends", () => {
    const clock = new FakeClock();
    let expired = 0;
    const timer = new SleepTimer(clock, () => expired++);
    const seen: string[] = [];
    timer.subscribe(() => seen.push(JSON.stringify(timer.getState())));
    timer.forMinutes(1);
    clock.advance(400);
    clock.advance(400);
    expect(timer.getState()).toEqual({ kind: "minutes", minutes: 1, endsAt: 60_000, remaining: 60 });
    clock.advance(500);
    expect(timer.getState()).toMatchObject({ remaining: 59 });
    clock.advance(58_700);
    expect([timer.getState().kind, expired, clock.running]).toEqual(["off", 1, 0]);
    clock.advance(60_000);
    expect(expired).toBe(1);
    expect(seen).toHaveLength(3);
  });

  test("choosing a new time replaces the old one, and the end of a chapter also ends on a track change", () => {
    const clock = new FakeClock();
    let expired = 0;
    const timer = new SleepTimer(clock, () => expired++);
    timer.forMinutes(5);
    timer.forMinutes(10);
    expect(clock.running).toBe(1);
    timer.untilChapterEnds(0, 600);
    expect(clock.running).toBe(0);
    timer.observe(place(0, 300));
    expect([expired, clock.waiting]).toEqual([0, 0]);
    timer.observe(place(1, 0));
    expect([expired, timer.getState().kind]).toEqual([1, "off"]);
    timer.observe(place(2, 0));
    expect(expired).toBe(1);
    timer.destroy();
  });

  test("the end of a chapter stops exactly at its boundary, at the playback speed, and never while paused", () => {
    const clock = new FakeClock();
    let expired = 0;
    const timer = new SleepTimer(clock, () => expired++);
    timer.untilChapterEnds(0, 600);
    timer.observe(place(0, 598.9));
    expect(clock.waiting).toBe(0);
    timer.observe(place(0, 599.5, { rate: 2 }));
    expect(clock.waiting).toBe(1);
    clock.advance(249);
    expect(expired).toBe(0);
    clock.advance(1);
    expect([expired, timer.getState().kind, clock.waiting]).toEqual([1, "off", 0]);

    timer.untilChapterEnds(0, 600);
    timer.observe(place(0, 599.5));
    timer.observe(place(0, 599.5, { playing: false }));
    expect(clock.waiting).toBe(0);
    timer.observe(place(0, 599.5));
    timer.observe(place(0, 599.5, { buffering: true }));
    expect(clock.waiting).toBe(0);
    clock.advance(5_000);
    expect(expired).toBe(1);
    timer.observe(place(0, 600, { playing: false }));
    expect(expired).toBe(2);

    timer.untilChapterEnds(0, 600);
    timer.observe(place(0, 599.5));
    timer.cancel();
    clock.advance(5_000);
    expect([expired, clock.waiting]).toEqual([2, 0]);
    timer.destroy();
  });

  test("a chapter that ends with its track is left to the track's own end, and one just before it still stops on time", () => {
    const clock = new FakeClock();
    let expired = 0;
    const timer = new SleepTimer(clock, () => expired++);
    timer.untilChapterEnds(0, 3599.2);
    timer.observe(place(0, 3599));
    expect(clock.waiting).toBe(1);
    clock.advance(200);
    expect(expired).toBe(1);
    timer.untilChapterEnds(0, 3600);
    timer.observe(place(0, 3599.5));
    expect([expired, clock.waiting]).toEqual([1, 0]);
    timer.observe(place(1, 0));
    expect(expired).toBe(2);
    timer.untilChapterEnds(1, 1800);
    timer.observe(place(1, 1799.9, { duration: 1800, finished: true }));
    expect(expired).toBe(3);
    timer.destroy();
  });
});
