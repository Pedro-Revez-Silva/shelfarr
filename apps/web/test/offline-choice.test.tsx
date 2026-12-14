import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { render, screen } from "@testing-library/react";
import type { Boot, PublicationSummary } from "../src/contract";
import { OfflineProvider, type Offline } from "../src/offline/context";
import { OfflineChoice, OfflineListening } from "../src/offline/SaveForOffline";
import { createServices, ServicesProvider } from "../src/services";
import { MemoryOfflineStore } from "./offline-helpers";
import { ACCOUNT, boot, summary } from "./helpers";
import { installClassicEnvironment, type Environment } from "./read-helpers";

const OFFLINE = { worker: `${boot.mount}/read/offline-worker.js`, scope: `${boot.mount}/read/`, downloads: `${boot.mount}/read/downloads` };
const listen = summary({ id: "8", title: "Spoken", action: "listen", book_type: "audiobook", format_label: "Audiobook", reader_url: "/sub/read/8" });

function offline(confirmed: boolean): Offline {
  return { boot: OFFLINE, store: new MemoryOfflineStore(), confirmation: confirmed ? { account: ACCOUNT, confirmedAt: Date.now(), validForMs: 3_600_000 } : null, connected: true, confirm: async () => ({ account: ACCOUNT, confirmedAt: Date.now(), validForMs: 3_600_000 }), sync: null };
}

function show(children: React.ReactNode, appBoot: Boot, confirmed: boolean) {
  const services = createServices({ boot: appBoot, csrfToken: () => "token", fetcher: (async () => new Response(null, { status: 404 })) as unknown as typeof fetch });
  return render(
    <ServicesProvider services={services}>
      <OfflineProvider value={offline(confirmed)}>
        <ul>{children}</ul>
      </OfflineProvider>
    </ServicesProvider>,
  );
}

let environment: Environment;
beforeEach(() => {
  environment = installClassicEnvironment();
});
afterEach(() => environment.restore());

describe("offline choices for audiobooks in the Rails library", () => {
  test("a browser that can't keep downloads, such as one on a plain HTTP address, is not sent to the player to download", () => {
    environment.restore();
    const railsBoot: Boot = { ...boot, offline: OFFLINE };
    const readBoot: Boot = { ...boot, read: { base: "/sub", account: "/sub/read/offline/account", publications: "/sub/read/offline/publications", downloads: "/sub/read/downloads" } };
    show(<OfflineListening href="/sub/read/8" />, railsBoot, true);
    expect(screen.queryByRole("heading", { name: "Offline listening" })).toBeNull();
    show(<OfflineListening href="/sub/read/8" />, readBoot, false);
    show(<OfflineChoice publication={listen} />, railsBoot, true);
    show(<OfflineChoice publication={listen} />, readBoot, false);
    expect(screen.queryByRole("link", { name: /Download in the/ })).toBeNull();
  });

  test("a secure browser that can't stream a download into storage is not sent to the player either", () => {
    const saved = Object.getOwnPropertyDescriptor(globalThis, "TransformStream");
    Object.defineProperty(globalThis, "TransformStream", { value: undefined, configurable: true, writable: true });
    try {
      const railsBoot: Boot = { ...boot, offline: OFFLINE };
      show(<OfflineListening href="/sub/read/8" />, railsBoot, true);
      show(<OfflineChoice publication={listen} />, railsBoot, true);
      expect(screen.queryByRole("heading", { name: "Offline listening" })).toBeNull();
      expect(screen.queryByRole("link", { name: /Download in the/ })).toBeNull();
    } finally {
      if (saved) Object.defineProperty(globalThis, "TransformStream", saved);
    }
  });

  test("the details notice points to the player once the account is confirmed, and stays away before", () => {
    const railsBoot: Boot = { ...boot, offline: OFFLINE };
    const before = show(<OfflineListening href="/sub/read/8" />, railsBoot, false);
    expect(screen.queryByRole("heading", { name: "Offline listening" })).toBeNull();
    before.unmount();
    show(<OfflineListening href="/sub/read/8" />, railsBoot, true);
    expect(screen.getByRole("link", { name: "Download in the player" }).getAttribute("href")).toBe("/sub/read/8");
  });

  test("a book card sends audiobooks to the player for downloading, keeps ebooks on their own save control and other formats on the web reader", async () => {
    const railsBoot: Boot = { ...boot, offline: OFFLINE };
    const audio = show(<OfflineChoice publication={listen} />, railsBoot, true);
    expect(screen.getByRole("link", { name: "Download in the reader" }).getAttribute("href")).toBe("/sub/read/8");
    audio.unmount();
    const waiting = show(<OfflineChoice publication={listen} />, railsBoot, false);
    expect(screen.queryByRole("link", { name: "Download in the reader" })).toBeNull();
    waiting.unmount();
    const ebook = show(<OfflineChoice publication={summary({ id: "7", action: "read", format_label: "Ebook", reader_url: "/sub/read/7" })} />, railsBoot, true);
    expect(await screen.findByRole("button", { name: "Save for offline reading" })).toBeTruthy();
    expect(screen.queryByRole("link", { name: "Download in the reader" })).toBeNull();
    ebook.unmount();
    show(<OfflineChoice publication={summary({ id: "9", action: "read", format_label: "PDF", reader_url: "/sub/read/9" }) as PublicationSummary} />, railsBoot, true);
    expect(screen.queryByRole("link", { name: "Download in the reader" })).toBeNull();
    expect(screen.getByRole("link", { name: "Download it in the web reader" }).getAttribute("href")).toBe("/sub/read/9");
  });
});
