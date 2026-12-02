import { afterEach } from "bun:test";
import { GlobalRegistrator } from "@happy-dom/global-registrator";

export const nativeWeb = { AbortController: globalThis.AbortController, AbortSignal: globalThis.AbortSignal, ReadableStream: globalThis.ReadableStream, TransformStream: globalThis.TransformStream };

GlobalRegistrator.register({ url: "http://shelf.test/sub/preview/library", width: 1024, height: 768 });

const { cleanup } = await import("@testing-library/react");
afterEach(() => {
  cleanup();
  window.sessionStorage.clear();
  window.history.replaceState(null, "", "/sub/preview/library");
});
