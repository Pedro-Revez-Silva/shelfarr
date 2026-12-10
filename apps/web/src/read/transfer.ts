import type { DownloadState } from "./classic";

export function transferShown(state: DownloadState): boolean {
  return state.kind === "downloading" || ((state.kind === "paused" || state.kind === "failed") && state.done > 0);
}

export function transferFraction(state: DownloadState, received: number): number {
  if (state.kind === "none" || state.kind === "ready" || !state.total) return 0;
  const done = state.done + (state.kind === "downloading" ? received : 0);
  return Math.min(state.total, done) / state.total;
}
