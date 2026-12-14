import { describe, expect, test } from "bun:test";
import { fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { resetFirstPage } from "../src/components/PageHeading";
import { GoApp } from "../src/go/GoApp";
import { goBoot, libraryServer, renderGo, signedIn } from "./go-helpers";
import { ACCOUNT, page, summary } from "./helpers";

const tracks = [
  { id: "a".repeat(64), filename: "Part 1.wav", format: "wav", media_type: "audio/wav", size_bytes: 10, position: 0, url: `/preview/api/v1/accounts/${ACCOUNT}/library/8/assets/${"a".repeat(64)}` },
  { id: "b".repeat(64), filename: "Part 2.wav", format: "wav", media_type: "audio/wav", size_bytes: 10, position: 1, url: `/preview/api/v1/accounts/${ACCOUNT}/library/8/assets/${"b".repeat(64)}` },
];

describe("the Go reader view", () => {
  test("loads the account-bound reader description after sign-in and shows the player without saving anything", async () => {
    const server = libraryServer(() => signedIn()).on("GET", /\/api\/v1\/library\/8\/reader$/, () => ({
      body: { account: ACCOUNT, publication: { id: "8", title: "Spoken Sampler", author: "S. Voice", book_type: "audiobook", content_kind: "book", reading_status: "unread", assets: tracks, other_formats: [], progress: null } },
    }));
    resetFirstPage();
    window.history.replaceState(null, "", "/preview/library/8/read");
    render(<GoApp boot={{ ...goBoot("reader"), reader_engine: "/preview/assets/reader-engine.0123456789abcdef.js" }} fetcher={server.fetcher} />);
    await screen.findByRole("heading", { level: 1, name: "Spoken Sampler" });
    expect(screen.getByText("Track 1 of 2").className).toBe("player-track-badge");
    expect(document.querySelector(".player-track-name")?.textContent).toBe("Part 1");
    expect(screen.getByRole("list", { name: "Tracks" })).toBeTruthy();
    expect(screen.getByRole("button", { name: "Previous track" })).toBeTruthy();
    expect(screen.getByRole("button", { name: "Next track" })).toBeTruthy();
    expect(screen.getByRole("link", { name: "Back to the book" }).getAttribute("href")).toBe("/preview/library/8");
    expect(document.title).toBe("Spoken Sampler · Shelfarr");
    const [request] = server.called("GET", /\/library\/8\/reader$/);
    expect(request?.headers["x-shelfarr-account"]).toBe(ACCOUNT);
    expect(server.called("PUT", /progress$/)).toHaveLength(0);
    expect(document.querySelector("audio")?.getAttribute("src")).toBe(tracks[0]?.url ?? "");
  });

  test("a PDF-only book says it cannot be opened here instead of showing a reader", async () => {
    const server = libraryServer(() => signedIn()).on("GET", /\/api\/v1\/library\/9\/reader$/, () => ({
      body: { account: ACCOUNT, publication: { id: "9", title: "Paper Only", author: null, book_type: "ebook", content_kind: "book", reading_status: "unread", assets: [], other_formats: ["pdf"], progress: null } },
    }));
    resetFirstPage();
    window.history.replaceState(null, "", "/preview/library/9/read");
    render(<GoApp boot={{ ...goBoot("reader"), reader_engine: "/preview/assets/reader-engine.0123456789abcdef.js" }} fetcher={server.fetcher} />);
    await screen.findByRole("heading", { level: 2, name: "This book can't be opened in this browser yet" });
    expect(screen.getByRole("note").textContent).toContain("Its PDF file is kept on the server");
  });
});

const chapteredTracks = [
  { ...tracks[0]!, audio_timeline: { duration_seconds: 3600, chapters: [{ title: "Opening", start_seconds: 0, end_seconds: 600 }, { title: null, start_seconds: 600, end_seconds: 1500 }, { title: "The Storm", start_seconds: 1500, end_seconds: 3600 }] } },
  { ...tracks[1]!, audio_timeline: { duration_seconds: 1800, chapters: [] } },
];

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

function openPlayer(assets: unknown[], progress: unknown = null) {
  const server = libraryServer(() => signedIn())
    .on("GET", /\/api\/v1\/library\/8\/reader$/, () => ({
      body: { account: ACCOUNT, publication: { id: "8", title: "Spoken Sampler", author: "S. Voice", book_type: "audiobook", content_kind: "book", reading_status: "in_progress", assets, other_formats: [], progress } },
    }))
    .on("PUT", /\/api\/v1\/library\/8\/progress$/, (request) => ({
      body: { account: ACCOUNT, progress: { ...(request.body as object), locator: null, version: 2, updated_at: "2026-11-30T12:00:00.000Z" } },
    }));
  resetFirstPage();
  window.history.replaceState(null, "", "/preview/library/8/read");
  render(<GoApp boot={{ ...goBoot("reader"), reader_engine: "/preview/assets/reader-engine.0123456789abcdef.js" }} fetcher={server.fetcher} />);
  return server;
}

const savedAt = (asset_id: string, position_seconds: number) => ({ asset_id, locator: null, position_seconds, version: 1, observed_at: "2026-11-30T11:00:00.000Z", updated_at: "2026-11-30T11:00:01.000Z", client_mutation_id: "server-1" });
const audioElement = () => document.querySelector("audio") as HTMLAudioElement;
const playerText = (selector: string) => document.querySelector(selector)?.textContent;

describe("the Go audiobook chapters", () => {
  test("shows the chapter at the saved place with its elapsed and remaining time, the track position and the time left in the book", async () => {
    const restore = mediaLengths({ [tracks[0]!.url]: 3600, [tracks[1]!.url]: 1800 });
    try {
      openPlayer(chapteredTracks, savedAt(tracks[0]!.id, 700));
      const slider = await screen.findByRole("slider", { name: "Position in this chapter" });
      await waitFor(() => expect((slider as HTMLInputElement).disabled).toBe(false));
      expect(playerText(".player-chapter")).toBe("Chapter 2 of 3");
      expect([slider.getAttribute("max"), (slider as HTMLInputElement).value, slider.getAttribute("aria-valuetext")]).toEqual(["900", "100", "1:40 of 15:00, 13:20 left in this chapter"]);
      expect(playerText(".player-times")).toBe("1:40-13:20");
      expect([...document.querySelectorAll(".player-overall > span")].map((span) => span.textContent)).toEqual(["1:18:20 left in the book"]);
      expect(screen.getByRole("heading", { level: 2, name: "Chapters in this track (3)" })).toBeTruthy();
      const list = screen.getByRole("list", { name: "Chapters in this track" });
      const choices = within(list).getAllByRole("button");
      expect(choices.map((choice) => [choice.getAttribute("aria-label"), choice.getAttribute("aria-current")])).toEqual([
        ["Opening, 10:00", null],
        ["Chapter 2, 15:00", "true"],
        ["The Storm, 35:00", null],
      ]);
      expect([screen.getByRole("button", { name: "Previous chapter" }), screen.getByRole("button", { name: "Next chapter" })].every((button) => !(button as HTMLButtonElement).disabled)).toBe(true);
      const toggle = screen.getByRole("button", { name: "Chapters" });
      expect(toggle.getAttribute("aria-expanded")).toBe("false");
      fireEvent.click(toggle);
      expect([toggle.getAttribute("aria-expanded"), document.getElementById(toggle.getAttribute("aria-controls") ?? "")?.getAttribute("data-open")]).toEqual(["true", "true"]);
      expect(screen.getByRole("button", { name: "Tracks, track 1 of 2" })).toBeTruthy();
    } finally {
      restore();
    }
  });

  test("choosing a chapter plays from its start and saves that place in the track's own time", async () => {
    const restore = mediaLengths({ [tracks[0]!.url]: 3600, [tracks[1]!.url]: 1800 });
    try {
      const server = openPlayer(chapteredTracks, savedAt(tracks[0]!.id, 700));
      const slider = await screen.findByRole("slider", { name: "Position in this chapter" });
      await waitFor(() => expect((slider as HTMLInputElement).disabled).toBe(false));
      fireEvent.click(await screen.findByRole("button", { name: "The Storm, 35:00" }));
      expect(audioElement().currentTime).toBe(1500);
      await waitFor(() => expect(playerText(".player-chapter")).toBe("The Storm"));
      expect(screen.getByRole("button", { name: "The Storm, 35:00" }).getAttribute("aria-current")).toBe("true");
      await waitFor(() => expect(server.called("PUT", /progress$/).length).toBeGreaterThan(0));
      expect(server.called("PUT", /progress$/).at(-1)?.body).toMatchObject({ asset_id: tracks[0]!.id, position_seconds: 1500 });
    } finally {
      restore();
    }
  });

  test("a drag started in one chapter lands in that chapter even when playback reaches the next one first", async () => {
    const restore = mediaLengths({ [tracks[0]!.url]: 3600, [tracks[1]!.url]: 1800 });
    try {
      openPlayer(chapteredTracks, savedAt(tracks[0]!.id, 590));
      const slider = (await screen.findByRole("slider", { name: "Position in this chapter" })) as HTMLInputElement;
      await waitFor(() => expect(slider.disabled).toBe(false));
      fireEvent.input(slider, { target: { value: "300" } });
      audioElement().currentTime = 605;
      fireEvent(audioElement(), new Event("timeupdate"));
      expect(playerText(".player-chapter")).toBe("Opening");
      expect([slider.getAttribute("max"), slider.value]).toEqual(["600", "300"]);
      fireEvent.change(slider, { target: { value: "300" } });
      expect(audioElement().currentTime).toBe(300);
      await waitFor(() => expect(playerText(".player-chapter")).toBe("Opening"));
    } finally {
      restore();
    }
  });

  test("Go to a time seeks relative to the chapter and explains a time it cannot use", async () => {
    const restore = mediaLengths({ [tracks[0]!.url]: 3600, [tracks[1]!.url]: 1800 });
    try {
      openPlayer(chapteredTracks, savedAt(tracks[0]!.id, 700));
      const slider = (await screen.findByRole("slider", { name: "Position in this chapter" })) as HTMLInputElement;
      await waitFor(() => expect(slider.disabled).toBe(false));
      expect(screen.queryByRole("textbox", { name: "Go to a time in this chapter" })).toBeNull();
      fireEvent.click(screen.getByRole("button", { name: "Go to a time" }));
      const field = screen.getByRole("textbox", { name: "Go to a time in this chapter" }) as HTMLInputElement;
      expect(document.activeElement).toBe(field);
      const go = screen.getByRole("button", { name: "Go" });
      const error = () => document.getElementById(field.getAttribute("aria-describedby")?.split(" ")[1] ?? "")?.textContent ?? null;
      fireEvent.change(field, { target: { value: "1:2" } });
      fireEvent.click(go);
      expect([field.getAttribute("aria-invalid"), error(), document.activeElement === field]).toEqual(["true", "Enter a time like 12:34 or 1:02:03.", true]);
      expect(audioElement().currentTime).toBe(700);
      fireEvent.change(field, { target: { value: "1:00:01" } });
      expect([field.getAttribute("aria-invalid"), field.getAttribute("aria-describedby")?.split(" ")]).toEqual(["false", [expect.any(String)]]);
      fireEvent.click(go);
      expect(error()).toBe("That is past the end of this chapter, which is 15:00 long.");
      expect(audioElement().currentTime).toBe(700);
      fireEvent.change(field, { target: { value: "5:03" } });
      fireEvent.submit(field.form!);
      expect([audioElement().currentTime, field.value, field.getAttribute("aria-invalid")]).toEqual([903, "", "false"]);
      expect(screen.getByRole("button", { name: "Go to a time" }).getAttribute("aria-expanded")).toBe("false");
      await waitFor(() => expect(playerText(".player-chapter")).toBe("Chapter 2 of 3"));
    } finally {
      restore();
    }
  });

  test("typing a time keeps its chapter when playback crosses a boundary", async () => {
    const restore = mediaLengths({ [tracks[0]!.url]: 3600 });
    try {
      openPlayer(chapteredTracks, savedAt(tracks[0]!.id, 590));
      const slider = await screen.findByRole<HTMLInputElement>("slider", { name: "Position in this chapter" });
      await waitFor(() => expect(slider.disabled).toBe(false));
      fireEvent.click(screen.getByRole("button", { name: "Go to a time" }));
      const field = screen.getByRole<HTMLInputElement>("textbox", { name: "Go to a time in this chapter" });
      fireEvent.change(field, { target: { value: "5:00" } });
      audioElement().currentTime = 605;
      fireEvent(audioElement(), new Event("timeupdate"));
      expect(field.value).toBe("5:00");
      fireEvent.submit(field.form!);
      expect(audioElement().currentTime).toBe(300);
    } finally {
      restore();
    }
  });

  test("without a usable timeline the player keeps the track scrubber, takes an exact time and typing a space there does not toggle playback", async () => {
    const restore = mediaLengths({ [tracks[0]!.url]: 24, [tracks[1]!.url]: 24 });
    try {
      openPlayer([{ ...tracks[0]!, audio_timeline: { duration_seconds: 24, chapters: [{ title: "Backwards", start_seconds: 10, end_seconds: 4 }] } }, { ...tracks[1]!, audio_timeline: { duration_seconds: "unknown" } }]);
      const slider = (await screen.findByRole("slider", { name: "Position in this track" })) as HTMLInputElement;
      await waitFor(() => expect(slider.disabled).toBe(false));
      expect([slider.getAttribute("max"), playerText(".player-times"), document.querySelector(".player-chapter"), screen.queryByRole("list", { name: /Chapters/ }), document.querySelector(".player-overall")]).toEqual(["24", "0:00-0:24", null, null, null]);
      fireEvent.click(screen.getByRole("button", { name: "Go to a time" }));
      const field = screen.getByRole("textbox", { name: "Go to a time in this track" });
      fireEvent.keyDown(field, { key: " " });
      expect(audioElement().paused).toBe(true);
      fireEvent.change(field, { target: { value: "0:12" } });
      fireEvent.click(screen.getByRole("button", { name: "Go" }));
      expect(audioElement().currentTime).toBe(12);
      await waitFor(() => expect(slider.value).toBe("12"));
    } finally {
      restore();
    }
  });
});

describe("Go Library links", () => {
  test("Keep going opens EPUBs and audiobooks in the Go reader and leaves PDFs as a label", async () => {
    const items = [
      summary({ id: "7", title: "Text Book", progress_label: "12% read", reading_status: "in_progress" }),
      summary({ id: "8", title: "Spoken Book", action: "listen", book_type: "audiobook", format_label: "Audiobook", progress_label: "Resume at 0:17", reading_status: "in_progress" }),
      summary({ id: "9", title: "Paper Book", format_label: "PDF", progress_label: "Page 3", reading_status: "in_progress" }),
    ];
    const server = libraryServer(() => signedIn())
      .on("GET", /\/api\/v1\/continue/, () => ({ body: { account: ACCOUNT, items } }))
      .on("GET", /\/api\/v1\/library(\?|$)/, () => ({ body: page([summary()]) }));
    renderGo({ server, view: "library", url: "/preview/library" });
    const shelf = await screen.findByRole("region", { name: "Keep going" }).catch(() => screen.findByLabelText("Keep going"));
    await waitFor(() => expect(within(shelf).getAllByRole("heading", { level: 3 })).toHaveLength(3));
    const links = [...shelf.querySelectorAll("a.resume-link")].map((link) => link.getAttribute("href"));
    expect(links).toEqual(["/preview/library/7/read", "/preview/library/8/read"]);
    expect(within(shelf).getByText("Page 3").tagName).toBe("P");
    expect(screen.getByRole("note").textContent).toBe(
      "This experimental server lets you browse your library, read EPUBs and listen to audiobooks while online, and set reading status. PDFs, comics, downloads and offline reading are not available here yet.",
    );
  });
});

describe("the Go asset build", () => {
  test("ships the vendored EPUB engine byte for byte as the manifest's reader engine", () => {
    const directory = resolve(import.meta.dir, "..");
    const out = mkdtempSync(join(process.env["TMPDIR"] ?? directory, "build-go-"));
    try {
      const target = join(out, "assets");
      const build = Bun.spawnSync(["bun", "run", "build-go.ts", "--out", target], { cwd: directory, stdout: "pipe", stderr: "pipe" });
      expect(build.exitCode).toBe(0);
      const manifest = JSON.parse(readFileSync(join(target, "manifest.json"), "utf8"));
      const engine = manifest.entry.reader_engine as string;
      expect(engine).toMatch(/^reader-engine\.[0-9a-f]{16}\.js$/);
      expect(Buffer.compare(readFileSync(join(target, engine)), readFileSync(resolve(directory, "../../vendor/javascript/consumer_reader_engine.js")))).toBe(0);
      expect(manifest.files[engine].size).toBe(readFileSync(join(target, engine)).byteLength);
      expect(readFileSync(join(target, manifest.entry.script as string), "utf8")).not.toContain("epubjs");
    } finally {
      rmSync(out, { recursive: true, force: true });
    }
  });
});
