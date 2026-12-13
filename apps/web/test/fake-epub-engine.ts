type Listener = (value: unknown) => void;
type Place = { start: { cfi: string; href: string; index: number; displayed: { page: number; total: number } } };

const SECTIONS = ["one.xhtml", "two.xhtml"];

export const engineLog: { themes: Record<string, Record<string, string>>[]; overrides: Record<string, string>; displayed: (string | undefined)[] } = { themes: [], overrides: {}, displayed: [] };

export function resetEngineLog(): void {
  engineLog.themes = [];
  engineLog.overrides = {};
  engineLog.displayed = [];
}

function place(index: number, page: number): Place {
  return { start: { cfi: `epubcfi(/6/${index * 2 + 2}!/4/${page * 2}/1:0)`, href: SECTIONS[index] ?? "one.xhtml", index, displayed: { page, total: 3 } } };
}

export function ePub() {
  let current = place(0, 1);
  const listeners: Record<string, Listener> = {};
  const relocate = () => setTimeout(() => listeners["relocated"]?.(current), 0);
  const rendition = {
    display: async (target?: string) => {
      engineLog.displayed.push(target);
      const section = target ? SECTIONS.indexOf(target.split("#")[0] ?? "") : -1;
      if (section >= 0) current = place(section, 1);
      relocate();
    },
    next: async () => {
      current = place(current.start.index, Math.min(3, current.start.displayed.page + 1));
      relocate();
    },
    prev: async () => {
      current = place(current.start.index, Math.max(1, current.start.displayed.page - 1));
      relocate();
    },
    on: (event: string, listener: Listener) => {
      listeners[event] = listener;
    },
    hooks: { content: { register: () => undefined } },
    themes: {
      default: (rules: Record<string, Record<string, string>>) => engineLog.themes.push(rules),
      fontSize: (size: string) => (engineLog.overrides["font-size"] = size),
      override: (name: string, value: string) => (engineLog.overrides[name] = value),
      removeOverride: (name: string) => delete engineLog.overrides[name],
    },
    getContents: () => [],
    currentLocation: () => current,
    getRange: () => null,
    views: () => ({ all: () => [] }),
    reportLocation: async () => undefined,
  };
  return {
    open: async () => undefined,
    unpack: () => undefined,
    spine: { length: SECTIONS.length, spineItems: [], get: (target: number | string) => ({ href: typeof target === "string" ? target : (SECTIONS[target] ?? "one.xhtml"), index: typeof target === "number" ? target : Math.max(0, SECTIONS.indexOf(target)) }) },
    loaded: { navigation: Promise.resolve({ toc: [{ href: "one.xhtml", label: "The Beginning" }, { href: "two.xhtml", label: "The Storm", subitems: [{ href: "two.xhtml#harbor", label: "Harbor" }] }] }) },
    resolve: (href: string) => href,
    path: { relative: (path: string) => path.replace(/^\//, "") },
    renderTo: () => rendition,
    destroy: () => undefined,
  };
}

export const DOMPurify = Object.assign(() => undefined, { sanitize: (html: string) => html, addHook: () => undefined, removeHook: () => undefined });
