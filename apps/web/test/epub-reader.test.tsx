import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { resolve } from "node:path";
import { APPEARANCE_KEY } from "../src/reader/appearance";
import { EpubReader } from "../src/reader/EpubReader";
import { ReaderFrame } from "../src/reader/ReaderFrame";
import { createServices, ServicesProvider } from "../src/services";
import { engineLog, resetEngineLog } from "./fake-epub-engine";
import { boot } from "./helpers";
import { asset } from "./offline-helpers";

const ENGINE = resolve(import.meta.dir, "fake-epub-engine.ts");

function renderReader(options: { narration?: Parameters<typeof EpubReader>[0]["narration"]; source?: boolean } = {}) {
  const services = createServices({ boot, csrfToken: () => "token", fetcher: (async () => new Response(null, { status: 404 })) as unknown as typeof fetch });
  const source = options.source === false ? {} : { source: async () => new ArrayBuffer(8) };
  return render(
    <ServicesProvider services={services}>
      <ReaderFrame id="7" title="Saved Book" author="A. Writer" layout="reading" footer={<p className="save-status">Your place is saved to your account.</p>}>
        <EpubReader asset={asset()} start={null} savedElsewhere={false} engine={ENGINE} record={() => undefined} registerPlace={() => undefined} narration={options.narration ?? null} {...source} />
      </ReaderFrame>
    </ServicesProvider>,
  );
}

const location = () => document.querySelector(".epub-location")?.textContent;

beforeEach(() => {
  resetEngineLog();
  window.localStorage.removeItem(APPEARANCE_KEY);
});

afterEach(() => {
  window.localStorage.removeItem(APPEARANCE_KEY);
});

describe("the EPUB reader shell", () => {
  test("keeps the title, contents, appearance and save state in slim bars around a full-height page", async () => {
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    const bar = screen.getByRole("banner");
    expect(within(bar).getByRole("heading", { level: 1, name: "Saved Book" })).toBeTruthy();
    expect(within(bar).getByRole("button", { name: "Contents" })).toBeTruthy();
    expect(within(bar).getByRole("button", { name: "Appearance" })).toBeTruthy();
    const back = screen.getByRole("link", { name: "Back to the book" });
    expect(back.getAttribute("href")).toBe(`${boot.mount}/library/7`);
    expect(back.querySelector(".reader-back-word")?.textContent).toBe("Back");
    expect(back.querySelector(".reader-back-rest")?.textContent).toBe(" to the book");
    const controls = document.querySelector(".page-controls") as HTMLElement;
    expect(within(controls).getByText("Your place is saved to your account.")).toBeTruthy();
    expect(document.querySelector(".reader-footer")).toBeNull();
    expect(screen.queryByRole("combobox")).toBeNull();
    expect((document.querySelector(".page-progress-fill") as HTMLElement).style.getPropertyValue("--progress")).toBe("16.7%");
    expect(document.querySelector(".reader-notes")).toBeNull();
  });

  test("the contents drawer lists the chapters, marks the current one and opens the one chosen", async () => {
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    const toggle = screen.getByRole("button", { name: "Contents" });
    const drawer = document.getElementById(toggle.getAttribute("aria-controls") ?? "") as HTMLElement;
    expect([drawer.hidden, toggle.getAttribute("aria-expanded")]).toEqual([true, "false"]);
    fireEvent.click(toggle);
    const nav = screen.getByRole("navigation", { name: "Table of contents" });
    const entries = within(nav).getAllByRole("button").filter((button) => button.classList.contains("toc-entry"));
    expect(entries.map((entry) => [entry.textContent, entry.getAttribute("aria-current"), entry.style.getPropertyValue("--depth")])).toEqual([
      ["The Beginning", "true", "0"],
      ["The Storm", null, "0"],
      ["Harbor", null, "1"],
    ]);
    expect(document.activeElement).toBe(entries[0] ?? null);
    fireEvent.click(within(nav).getByRole("button", { name: "The Storm" }));
    expect(drawer.hidden).toBe(true);
    expect(document.activeElement).toBe(toggle);
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 2"));
    expect(engineLog.displayed).toContain("two.xhtml");
    fireEvent.click(toggle);
    fireEvent.keyDown(document, { key: "Escape" });
    expect(drawer.hidden).toBe(true);
  });

  test("Appearance changes the theme, text size, font and spacing of the page and remembers them", async () => {
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    expect([engineLog.overrides["font-size"], engineLog.overrides["line-height"], engineLog.overrides["font-family"]?.startsWith("Georgia")]).toEqual(["105%", "1.7", true]);
    const trigger = screen.getByRole("button", { name: "Appearance" });
    fireEvent.click(trigger);
    const panel = screen.getByRole("dialog", { name: "Appearance" });
    expect(within(panel).getByRole("button", { name: /Match app/ }).getAttribute("aria-pressed")).toBe("true");

    fireEvent.click(within(panel).getByRole("button", { name: /Sepia/ }));
    expect(document.querySelector(".epub")?.getAttribute("data-reading-theme")).toBe("sepia");
    await waitFor(() => expect([engineLog.overrides["color"], engineLog.overrides["background"]]).toEqual(["#3b2e20", "#f4ead5"]));
    fireEvent.click(within(panel).getByRole("button", { name: /Dark/ }));
    await waitFor(() => expect(engineLog.overrides["background"]).toBe("#1b1713"));

    fireEvent.click(within(panel).getByRole("button", { name: "Larger text" }));
    await waitFor(() => expect(within(panel).getByText("115%")).toBeTruthy());
    expect(engineLog.overrides["font-size"]).toBe("115%");

    fireEvent.click(within(panel).getByRole("button", { name: "Sans" }));
    await waitFor(() => expect(engineLog.overrides["font-family"]?.startsWith("ui-sans-serif")).toBe(true));
    fireEvent.click(within(panel).getByRole("button", { name: "Publisher" }));
    await waitFor(() => expect("font-family" in engineLog.overrides).toBe(false));
    fireEvent.click(within(panel).getByRole("button", { name: "Relaxed" }));
    await waitFor(() => expect(engineLog.overrides["line-height"]).toBe("1.95"));

    expect(JSON.parse(window.localStorage.getItem(APPEARANCE_KEY) ?? "null")).toEqual({ theme: "dark", fontSize: 115, font: "publisher", spacing: "relaxed" });
    fireEvent.keyDown(document, { key: "Escape" });
    expect([panel.hidden, document.activeElement]).toEqual([true, trigger]);
  });

  test("a theme or font chosen while the text is still resizing is kept when the resize finishes", async () => {
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    fireEvent.click(screen.getByRole("button", { name: "Appearance" }));
    const panel = screen.getByRole("dialog", { name: "Appearance" });
    fireEvent.click(within(panel).getByRole("button", { name: "Larger text" }));
    fireEvent.click(within(panel).getByRole("button", { name: /Sepia/ }));
    fireEvent.click(within(panel).getByRole("button", { name: "Sans" }));
    await waitFor(() => expect(within(panel).getByText("115%")).toBeTruthy());
    expect(document.querySelector(".epub")?.getAttribute("data-reading-theme")).toBe("sepia");
    expect(within(panel).getByRole("button", { name: "Sans" }).getAttribute("aria-pressed")).toBe("true");
    expect(JSON.parse(window.localStorage.getItem(APPEARANCE_KEY) ?? "null")).toEqual({ theme: "sepia", fontSize: 115, font: "sans", spacing: "comfortable" });
  });

  test("a remembered appearance is applied when the next book opens, and an unreadable one falls back to the defaults", async () => {
    window.localStorage.setItem(APPEARANCE_KEY, JSON.stringify({ theme: "sepia", fontSize: 130, font: "sans", spacing: "compact" }));
    const first = renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    expect([engineLog.overrides["background"], engineLog.overrides["font-size"], engineLog.overrides["line-height"], engineLog.overrides["font-family"]?.startsWith("ui-sans-serif")]).toEqual(["#f4ead5", "130%", "1.45", true]);
    first.unmount();

    resetEngineLog();
    window.localStorage.setItem(APPEARANCE_KEY, JSON.stringify({ theme: "neon", fontSize: 900, font: "comic", spacing: 3 }));
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    expect([engineLog.overrides["font-size"], engineLog.overrides["line-height"]]).toEqual(["180%", "1.7"]);
    expect(document.querySelector(".epub")?.getAttribute("data-reading-theme")).toBe("auto");
  });

  test("text size stops shrinking at its smallest step", async () => {
    window.localStorage.setItem(APPEARANCE_KEY, JSON.stringify({ fontSize: 80 }));
    const first = renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    fireEvent.click(screen.getByRole("button", { name: "Appearance" }));
    let panel = screen.getByRole("dialog", { name: "Appearance" });
    expect(within(panel).getByText("80%")).toBeTruthy();
    expect((within(panel).getByRole("button", { name: "Smaller text" }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(panel).getByRole("button", { name: "Larger text" }) as HTMLButtonElement).disabled).toBe(false);
    first.unmount();

    window.localStorage.setItem(APPEARANCE_KEY, JSON.stringify({ fontSize: 90 }));
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    fireEvent.click(screen.getByRole("button", { name: "Appearance" }));
    panel = screen.getByRole("dialog", { name: "Appearance" });
    expect((within(panel).getByRole("button", { name: "Smaller text" }) as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(within(panel).getByRole("button", { name: "Smaller text" }));
    await waitFor(() => expect(within(panel).getByText("80%")).toBeTruthy());
    expect((within(panel).getByRole("button", { name: "Smaller text" }) as HTMLButtonElement).disabled).toBe(true);
  });

  test("text size stops growing at its largest step", async () => {
    window.localStorage.setItem(APPEARANCE_KEY, JSON.stringify({ fontSize: 170 }));
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    fireEvent.click(screen.getByRole("button", { name: "Appearance" }));
    const panel = screen.getByRole("dialog", { name: "Appearance" });
    expect((within(panel).getByRole("button", { name: "Larger text" }) as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(within(panel).getByRole("button", { name: "Larger text" }));
    await waitFor(() => expect(within(panel).getByText("180%")).toBeTruthy());
    expect((within(panel).getByRole("button", { name: "Larger text" }) as HTMLButtonElement).disabled).toBe(true);
    expect((within(panel).getByRole("button", { name: "Smaller text" }) as HTMLButtonElement).disabled).toBe(false);
  });

  test("the page's theme keeps images in their own proportions", async () => {
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    const rules = engineLog.themes[0] ?? {};
    expect(rules["img"]).toEqual({ "max-width": "100% !important", height: "auto !important", "object-fit": "contain !important" });
    expect(rules["svg"]).toEqual({ "max-width": "100% !important" });
    expect(rules["body"]?.["font-family"]).toBeUndefined();
  });

  test("the arrow keys and the edge buttons turn pages", async () => {
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    fireEvent.keyDown(document, { key: "ArrowRight" });
    await waitFor(() => expect(location()).toBe("Page 2 of 3 · Chapter 1"));
    fireEvent.click(screen.getByRole("button", { name: "Next page" }));
    await waitFor(() => expect(location()).toBe("Page 3 of 3 · Chapter 1"));
    fireEvent.click(screen.getByRole("button", { name: "Previous page" }));
    await waitFor(() => expect(location()).toBe("Page 2 of 3 · Chapter 1"));
  });

  test("full screen is offered only where the browser supports it", async () => {
    const root = document.documentElement as HTMLElement & { requestFullscreen?: () => Promise<void> };
    const requested: string[] = [];
    Object.defineProperty(document, "fullscreenEnabled", { value: true, configurable: true });
    root.requestFullscreen = async () => {
      requested.push("enter");
    };
    const supported = renderReader();
    try {
      await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
      fireEvent.click(screen.getByRole("button", { name: "Full screen" }));
      expect(requested).toEqual(["enter"]);
    } finally {
      supported.unmount();
      Reflect.deleteProperty(document, "fullscreenEnabled");
      Reflect.deleteProperty(root, "requestFullscreen");
    }
    renderReader();
    await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
    expect(screen.queryByRole("button", { name: "Full screen" })).toBeNull();
  });

  test("an audiobook pairing that can't narrate this file is a slim note the reader can dismiss", async () => {
    const network = globalThis.fetch;
    globalThis.fetch = (async () => new Response(new ArrayBuffer(8), { status: 200 })) as unknown as typeof fetch;
    try {
      renderReader({ source: false, narration: { summary: { status: "stale", source: "imported", reason: "The audiobook's files changed since the alignment was imported." }, audiobook: null, observedAt: null } });
      const note = await screen.findByText("The audiobook's files changed since the alignment was imported. Reading works as usual.");
      expect(note.closest(".reader-chip")).toBeTruthy();
      await waitFor(() => expect(location()).toBe("Page 1 of 3 · Chapter 1"));
      await act(async () => fireEvent.click(screen.getByRole("button", { name: "Dismiss this note" })));
      expect(screen.queryByText("The audiobook's files changed since the alignment was imported. Reading works as usual.")).toBeNull();
    } finally {
      globalThis.fetch = network;
    }
  });
});
