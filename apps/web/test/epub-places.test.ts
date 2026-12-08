import { describe, expect, test } from "bun:test";
import { places } from "../src/reader/shared";

const ORIGIN = window.location.origin;
const BASE = `${ORIGIN}/sub/read/8/assets/a/OEBPS/Text/one.xhtml`;
const OWN_IMAGE = `blob:${ORIGIN}/own-image`;
const OWN_STYLE = `blob:${ORIGIN}/own-style`;

type Hook = (node: Element, data: { attrName: string; attrValue: string; forceKeepAttr?: boolean }) => void;

function purifier(options: { fail?: boolean } = {}) {
  const added: Hook[] = [];
  const removed: unknown[] = [];
  const configs: Record<string, unknown>[] = [];
  return {
    added,
    removed,
    configs,
    addHook: (_entry: "uponSanitizeAttribute", hook: Hook) => {
      added.push(hook);
    },
    removeHook: (entry: "uponSanitizeAttribute", hook?: unknown) => {
      removed.push([entry, hook]);
    },
    sanitize: (html: string, config: Record<string, unknown>) => {
      configs.push(config);
      if (options.fail) throw new Error("purifier failed");
      return html;
    },
  };
}

const browser = (
  window as unknown as {
    happyDOM: {
      settings: { disableCSSFileLoading: boolean; handleDisabledFileLoadingAsSuccess: boolean };
    };
  }
).happyDOM;

function clean(body: string, base: string = BASE, images: Set<string> = new Set([OWN_IMAGE])): Document {
  const prevCss = browser.settings.disableCSSFileLoading;
  const prevQuiet = browser.settings.handleDisabledFileLoadingAsSuccess;
  browser.settings.disableCSSFileLoading = true;
  browser.settings.handleDisabledFileLoadingAsSuccess = true;
  try {
    const html = places.sanitizeSection(purifier(), `<html><head></head><body>${body}</body></html>`, { images, base });
    return new DOMParser().parseFromString(html, "text/html");
  } finally {
    browser.settings.disableCSSFileLoading = prevCss;
    browser.settings.handleDisabledFileLoadingAsSuccess = prevQuiet;
  }
}

const hrefOf = (document: Document, selector: string) => {
  const node = document.querySelector(selector);
  if (!node) throw new Error(`missing ${selector}`);
  return node.getAttribute("href") ?? node.getAttribute("xlink:href");
};

describe("sanitizing an EPUB section", () => {
  test("drops every scheme, protocol-relative, backslash and foreign link while keeping relative links inside the book", () => {
    const document = clean(
      [
        `<a id="js" href="javascript:alert(1)">x</a>`,
        `<a id="vb" href="VBScript:msgbox(1)">x</a>`,
        `<a id="spaced" href=" java\tscript:alert(1)">x</a>`,
        `<a id="data" href="data:text/html,x">x</a>`,
        `<a id="mail" href="mailto:someone@example.com">x</a>`,
        `<a id="slashes" href="//evil.example/y">x</a>`,
        `<a id="backslashes" href="\\\\evil.example/y">x</a>`,
        `<a id="mixed" href="/\\evil.example/y">x</a>`,
        `<a id="mixed-back" href="\\/evil.example/y">x</a>`,
        `<a id="foreign" href="https://evil.example/y">x</a>`,
        `<a id="same" href="${ORIGIN}/sub/read/8/assets/a/OEBPS/Text/two.xhtml">x</a>`,
        `<a id="note" href="#note-1">x</a>`,
        `<a id="next" href="two.xhtml#c2">x</a>`,
        `<a id="up" href="../Text/three.xhtml">x</a>`,
        `<map name="m"><area id="area" href="javascript:alert(1)"></map>`,
      ].join(""),
    );
    for (const id of ["js", "vb", "spaced", "data", "mail", "slashes", "backslashes", "mixed", "mixed-back", "foreign", "same", "area"]) expect([id, hrefOf(document, `#${id}`)]).toEqual([id, null]);
    expect(hrefOf(document, "#note")).toBe("#note-1");
    expect(hrefOf(document, "#next")).toBe("two.xhtml#c2");
    expect(hrefOf(document, "#up")).toBe("../Text/three.xhtml");
  });

  test("checks namespaced SVG links and keeps only the book's own images", () => {
    const document = clean(
      [
        `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">`,
        `<a id="svg-js" xlink:href="javascript:alert(1)"><text>x</text></a>`,
        `<a id="svg-back" xlink:href="\\\\evil.example/y"><text>x</text></a>`,
        `<a id="svg-plain" href="javascript:alert(1)"><text>x</text></a>`,
        `<a id="svg-note" xlink:href="#note"><text>x</text></a>`,
        `<image id="own" xlink:href="${OWN_IMAGE}"></image>`,
        `<image id="own-plain" href="${OWN_IMAGE}"></image>`,
        `<image id="stranger" xlink:href="blob:${ORIGIN}/not-from-the-book"></image>`,
        `<image id="remote" xlink:href="https://evil.example/i.png"></image>`,
        `</svg>`,
      ].join(""),
    );
    for (const id of ["svg-js", "svg-back", "svg-plain", "stranger", "remote"]) expect([id, hrefOf(document, `#${id}`)]).toEqual([id, null]);
    expect(hrefOf(document, "#svg-note")).toBe("#note");
    expect(hrefOf(document, "#own")).toBe(OWN_IMAGE);
    expect(hrefOf(document, "#own-plain")).toBe(OWN_IMAGE);
  });

  test("keeps only stylesheets the book itself turned into blobs on this origin", () => {
    const document = clean(
      [
        `<link id="own" rel="stylesheet" href="${OWN_STYLE}">`,
        `<link id="alternate" rel="Alternate  StyleSheet" href="${OWN_STYLE}">`,
        `<link id="foreign" rel="stylesheet" href="blob:https://evil.example/style">`,
        `<link id="icon" rel="icon" href="${OWN_STYLE}">`,
        `<link id="remote" rel="stylesheet" href="https://evil.example/style.css">`,
        `<link id="relative" rel="stylesheet" href="../Styles/book.css">`,
      ].join(""),
    );
    expect(hrefOf(document, "#own")).toBe(OWN_STYLE);
    expect(hrefOf(document, "#alternate")).toBe(OWN_STYLE);
    for (const id of ["foreign", "icon", "remote"]) expect([id, hrefOf(document, `#${id}`)]).toEqual([id, null]);
    expect(hrefOf(document, "#relative")).toBe("../Styles/book.css");
  });

  test("without a usable base it still removes every scheme and every escape out of the path", () => {
    for (const base of ["", "http://["]) {
      const document = clean(
        [
          `<a id="js" href="javascript:alert(1)">x</a>`,
          `<a id="backslashes" href="\\\\evil.example/y">x</a>`,
          `<a id="mixed" href="/\\evil.example/y">x</a>`,
          `<link id="style" rel="stylesheet" href="${OWN_STYLE}">`,
          `<a id="next" href="two.xhtml">x</a>`,
        ].join(""),
        base,
      );
      for (const id of ["js", "backslashes", "mixed", "style"]) expect([base, id, hrefOf(document, `#${id}`)]).toEqual([base, id, null]);
      expect(hrefOf(document, "#next")).toBe("two.xhtml");
    }
  });

  test("pins the section to its base and a locked-down content policy", () => {
    const document = clean("<p>x</p>");
    const [policy, anchor] = [...document.head.children];
    expect(policy?.getAttribute("http-equiv")).toBe("Content-Security-Policy");
    expect(policy?.getAttribute("content")).toContain("script-src 'none'");
    expect(policy?.getAttribute("content")).toContain("img-src data: blob:");
    expect(anchor?.nodeName).toBe("BASE");
    expect(anchor?.getAttribute("href")).toBe(BASE);
  });

  test("asks the purifier to drop active content and keeps the book's own images through its attribute hook", () => {
    const fake = purifier();
    places.sanitizeSection(fake, "<p>x</p>", { images: new Set([OWN_IMAGE]), base: BASE });
    const config = fake.configs[0] as { WHOLE_DOCUMENT: boolean; SANITIZE_NAMED_PROPS: boolean; FORBID_TAGS: string[]; FORBID_ATTR: string[] };
    expect(config.WHOLE_DOCUMENT).toBe(true);
    expect(config.SANITIZE_NAMED_PROPS).toBe(true);
    for (const tag of ["script", "iframe", "form", "base", "meta", "object", "embed", "area"]) expect(config.FORBID_TAGS).toContain(tag);
    expect(config.FORBID_ATTR).toEqual(["srcset", "action", "formaction"]);
    expect(fake.added).toHaveLength(1);
    expect(fake.removed).toEqual([["uponSanitizeAttribute", fake.added[0]]]);
    const hook = fake.added[0] as Hook;
    const decide = (tag: string, attrName: string, attrValue: string) => {
      const data: { attrName: string; attrValue: string; forceKeepAttr?: boolean } = { attrName, attrValue };
      hook(document.createElement(tag), data);
      return data.forceKeepAttr;
    };
    expect(decide("img", "src", OWN_IMAGE)).toBe(true);
    expect(decide("IMAGE", "xlink:href", OWN_IMAGE)).toBe(true);
    expect(decide("image", "href", OWN_IMAGE)).toBe(true);
    expect(decide("img", "src", `blob:${ORIGIN}/other`)).toBeUndefined();
    expect(decide("img", "alt", OWN_IMAGE)).toBeUndefined();
    expect(decide("a", "href", OWN_IMAGE)).toBeUndefined();
  });

  test("removes its purifier hook even when sanitizing fails", () => {
    const fake = purifier({ fail: true });
    expect(() => places.sanitizeSection(fake, "<p>x</p>", { images: new Set(), base: BASE })).toThrow("purifier failed");
    expect(fake.removed).toEqual([["uponSanitizeAttribute", fake.added[0]]]);
  });
});

describe("finding the links readers take over", () => {
  test("covers HTML links and SVG links in either attribute form, in HTML and XHTML documents", () => {
    const body = [
      `<a id="plain" href="two.xhtml">x</a>`,
      `<a id="empty" href="">x</a>`,
      `<a id="bare">x</a>`,
      `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">`,
      `<a id="svg-xlink" xlink:href="three.xhtml"><text id="inside">x</text></a>`,
      `<a id="svg-plain" href="four.xhtml"><text>x</text></a>`,
      `<a id="svg-bare"><text id="loose">x</text></a>`,
      `</svg>`,
      `<p id="para"><span id="deep">x</span><span id="fake" href="seven.xhtml">x</span></p>`,
    ].join("");
    const html = new DOMParser().parseFromString(`<html><body>${body}</body></html>`, "text/html");
    const xhtml = new DOMParser().parseFromString(`<html xmlns="http://www.w3.org/1999/xhtml"><body>${body}</body></html>`, "application/xhtml+xml");
    for (const document of [html, xhtml]) {
      expect(places.bookLinks(document).map((node) => node.id)).toEqual(["plain", "empty", "svg-xlink", "svg-plain"]);
      const node = (id: string) => document.getElementById(id);
      expect(places.linkHref(node("plain"))).toBe("two.xhtml");
      expect(places.linkHref(node("empty"))).toBe("");
      expect(places.linkHref(node("bare"))).toBeNull();
      expect(places.linkHref(node("svg-xlink"))).toBe("three.xhtml");
      expect(places.linkHref(node("svg-plain"))).toBe("four.xhtml");
      expect(places.linkHref(node("para"))).toBeNull();
      expect(places.linkHref(node("fake"))).toBeNull();
      expect(places.linkHref(null)).toBeNull();
      expect(places.linkAround(node("inside"))?.id).toBe("svg-xlink");
      expect(places.linkAround(node("plain"))?.id).toBe("plain");
      expect(places.linkAround(node("loose"))).toBeNull();
      expect(places.linkAround(node("deep"))).toBeNull();
      expect(places.linkAround(null)).toBeNull();
      expect(places.linkAround(document)).toBeNull();
    }
  });
});
