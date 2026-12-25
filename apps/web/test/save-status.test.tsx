import { describe, expect, test } from "bun:test";
import { render } from "@testing-library/react";
import type { StoredProgress } from "../src/contract";
import { PlaceStatusView } from "../src/read/PlaceStatusView";
import type { PlaceStatus } from "../src/read/progress";
import { SaveStatus } from "../src/reader/SaveStatus";
import type { SaveState } from "../src/reader/progress";

const remote: StoredProgress = { asset_id: "a".repeat(64), locator: null, position_seconds: 754, version: 3, observed_at: null, updated_at: "2026-11-30T11:00:01.000Z", client_mutation_id: "m" };
const noop = () => undefined;

function shown(element: HTMLElement) {
  const status = element.querySelector(".save-status") as HTMLElement;
  return { compact: status.classList.contains("save-status--compact"), short: status.querySelector(".save-status-short")?.textContent ?? null, full: status.querySelector(".save-status-full")?.textContent ?? "" };
}

describe("the compact save status", () => {
  test("the online reader shortens only the quiet states and keeps every prompt's explanation in full", () => {
    const cases: [SaveState, boolean, string | null][] = [
      [{ kind: "idle" }, true, "Autosave on"],
      [{ kind: "saving" }, true, "Saving…"],
      [{ kind: "saved" }, true, "Saved"],
      [{ kind: "remote", remote }, false, null],
      [{ kind: "uncertain" }, false, null],
      [{ kind: "conflict", remote, local: { asset_id: remote.asset_id, position_seconds: 10 } }, false, null],
    ];
    for (const [state, compact, short] of cases) {
      const view = render(<SaveStatus state={state} onRetry={noop} onKeep={noop} onUseRemote={noop} onDismiss={noop} />);
      const seen = shown(view.container);
      expect([state.kind, seen.compact, seen.short]).toEqual([state.kind, compact, short]);
      expect(seen.full.length).toBeGreaterThan(0);
      view.unmount();
    }
    const view = render(<SaveStatus state={{ kind: "remote", remote }} onRetry={noop} onKeep={noop} onUseRemote={noop} onDismiss={noop} />);
    expect(shown(view.container).full).toContain("A later place was saved on another device");
  });

  test("the classic reader shortens only the quiet states and keeps every prompt's explanation in full", () => {
    const cases: [PlaceStatus, boolean, string | null][] = [
      [{ kind: "idle" }, true, "Autosave on"],
      [{ kind: "kept" }, true, "Syncing…"],
      [{ kind: "syncing" }, true, "Saving…"],
      [{ kind: "saved" }, true, "Saved"],
      [{ kind: "remote", remote }, false, null],
      [{ kind: "storage" }, false, null],
      [{ kind: "offline" }, false, null],
    ];
    for (const [status, compact, short] of cases) {
      const view = render(<PlaceStatusView status={status} onRetry={noop} onKeep={noop} onUseRemote={noop} onDismiss={noop} />);
      const seen = shown(view.container);
      expect([status.kind, seen.compact, seen.short]).toEqual([status.kind, compact, short]);
      expect(seen.full.length).toBeGreaterThan(0);
      view.unmount();
    }
  });
});
