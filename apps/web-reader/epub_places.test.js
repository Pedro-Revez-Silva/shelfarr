import { expect, test } from "bun:test"
import { insideStreamBase, revokeBookBlobs, streamedResourceRequest } from "../../app/javascript/consumer_epub_places.js"

const BASE = new URL("https://reader.example/shelf/read/7/assets/abc/read_along/resources/")

test("insideStreamBase allows OPF-relative paths within the stream base and rejects escapes", () => {
  const book = {
    resolve(href) {
      if (href.includes("://")) return href
      return new URL(href, new URL("OEBPS/content.opf", BASE)).href
    }
  }
  expect(insideStreamBase(book, "chapter1.xhtml", BASE)).toBe(true)
  expect(insideStreamBase(book, "../styles/book.css", BASE)).toBe(true)
  expect(insideStreamBase(book, "../../secret.txt", BASE)).toBe(false)
  expect(insideStreamBase(book, "https://elsewhere.example/evil.css", BASE)).toBe(false)
  expect(insideStreamBase(book, "", BASE)).toBe(true)
})

test("streamedResourceRequest infers XML, XHTML, HTML, binary, blob, and JSON types and confines URLs", async () => {
  const parsed = []
  const prevParser = globalThis.DOMParser
  globalThis.DOMParser = class {
    parseFromString(text, mime) {
      parsed.push({ text, mime })
      return { mime, text, getElementsByTagName: () => [] }
    }
  }
  try {
    const responses = {
      "/shelf/read/7/assets/abc/read_along/resources/META-INF/container.xml": () => new Response("<container/>", { status: 200 }),
      "/shelf/read/7/assets/abc/read_along/resources/OEBPS/content.opf": () => new Response("<package/>", { status: 200 }),
      "/shelf/read/7/assets/abc/read_along/resources/OEBPS/chapter1.xhtml": () => new Response("<html/>", { status: 200 }),
      "/shelf/read/7/assets/abc/read_along/resources/OEBPS/cover.htm": () => new Response("<html/>", { status: 200 }),
      "/shelf/read/7/assets/abc/read_along/resources/OEBPS/style.css": () => new Response("body{}", { status: 200 }),
      "/shelf/read/7/assets/abc/read_along/resources/OEBPS/data.json": () => new Response('{"ok":true}', { status: 200 }),
      "/shelf/read/7/assets/abc/read_along/resources/OEBPS/img.png": () => new Response(new Uint8Array([1, 2, 3]), { status: 200 })
    }
    const fetcher = async (url, init) => {
      expect(init.credentials).toBe("same-origin")
      expect(init.redirect).toBe("error")
      const factory = responses[url]
      return factory ? factory() : new Response("", { status: 404 })
    }
    const req = streamedResourceRequest(BASE, { fetch: fetcher })

    const container = await req("META-INF/container.xml", null)
    expect(typeof container.getElementsByTagName).toBe("function")
    expect(container.mime).toBe("application/xml")

    const opf = await req("OEBPS/content.opf")
    expect(opf.mime).toBe("application/xml")

    const xhtml = await req("OEBPS/chapter1.xhtml")
    expect(xhtml.mime).toBe("application/xhtml+xml")

    const htm = await req("OEBPS/cover.htm")
    expect(htm.mime).toBe("text/html")

    expect(await req("OEBPS/style.css", "text")).toBe("body{}")
    expect(await req("OEBPS/data.json")).toEqual({ ok: true })
    expect(await req("OEBPS/img.png", "blob")).toBeInstanceOf(Blob)
    expect(await req("OEBPS/img.png", "binary")).toBeInstanceOf(ArrayBuffer)

    await expect(req("../outside.xml")).rejects.toThrow("must stay inside this book")
    await expect(req("https://elsewhere.example/evil.xml")).rejects.toThrow("must stay inside this book")
    await expect(req("OEBPS/missing.xml")).rejects.toThrow("404")
  } finally {
    globalThis.DOMParser = prevParser
  }
})

const PREFIX = "/shelf/read/7/assets/abc/read_along/resources/"

async function withParser(work) {
  const parsed = []
  const prevParser = globalThis.DOMParser
  globalThis.DOMParser = class {
    parseFromString(text, mime) {
      parsed.push({ text, mime })
      return { mime, text }
    }
  }
  try { return await work(parsed) } finally { globalThis.DOMParser = prevParser }
}

test("streamedResourceRequest falls back to the response Content-Type when the path has no known extension", async () => {
  await withParser(async () => {
    const types = {
      [`${PREFIX}OEBPS/chapter`]: "application/xhtml+xml; charset=utf-8",
      [`${PREFIX}OEBPS/figure`]: "IMAGE/SVG+XML",
      [`${PREFIX}OEBPS/notes.data`]: " text/xml ",
      [`${PREFIX}OEBPS/package`]: "application/xml",
      [`${PREFIX}OEBPS/smil`]: "application/smil+xml",
      [`${PREFIX}OEBPS/page`]: "text/html;charset=utf-8",
      [`${PREFIX}OEBPS/meta`]: "application/json",
      [`${PREFIX}OEBPS/.hidden`]: "application/xhtml+xml",
      [`${PREFIX}OEBPS/style.css`]: "text/css",
      [`${PREFIX}OEBPS/plain`]: null
    }
    const fetcher = async url => {
      const type = types[url.split("?")[0]]
      const body = type === "application/json" ? '{"meta":1}' : "<x/>"
      return new Response(body, { status: 200, headers: type ? { "Content-Type": type } : {} })
    }
    const req = streamedResourceRequest(BASE, { fetch: fetcher })
    expect((await req("OEBPS/chapter")).mime).toBe("application/xhtml+xml")
    expect((await req("OEBPS/figure")).mime).toBe("application/xhtml+xml")
    expect((await req("OEBPS/notes.data")).mime).toBe("application/xml")
    expect((await req("OEBPS/package")).mime).toBe("application/xml")
    expect((await req("OEBPS/smil")).mime).toBe("application/xml")
    expect((await req("OEBPS/page")).mime).toBe("text/html")
    expect(await req("OEBPS/meta")).toEqual({ meta: 1 })
    expect((await req("OEBPS/.hidden")).mime).toBe("application/xhtml+xml")
    expect(await req("OEBPS/style.css")).toBe("<x/>")
    expect(await req("OEBPS/plain")).toBe("<x/>")
    expect(await req("OEBPS/chapter", "text")).toBe("<x/>")
  })
})

test("streamedResourceRequest trusts known extensions over the Content-Type, case-insensitively and ignoring the query", async () => {
  await withParser(async () => {
    const seen = []
    const fetcher = async url => {
      seen.push(url)
      return new Response("<x/>", { status: 200, headers: { "Content-Type": "text/html" } })
    }
    const req = streamedResourceRequest(BASE, { fetch: fetcher })
    expect((await req("OEBPS/Chapter.XHTML")).mime).toBe("application/xhtml+xml")
    expect((await req("OEBPS/CONTENT.OPF")).mime).toBe("application/xml")
    expect((await req("OEBPS/toc.NCX?v=2#top")).mime).toBe("application/xml")
    expect((await req("OEBPS/chapter.xhtml?v=1")).mime).toBe("application/xhtml+xml")
    expect((await req("OEBPS/cover", "XHTML")).mime).toBe("application/xhtml+xml")
    expect(seen).toEqual([`${PREFIX}OEBPS/Chapter.XHTML`, `${PREFIX}OEBPS/CONTENT.OPF`, `${PREFIX}OEBPS/toc.NCX?v=2`, `${PREFIX}OEBPS/chapter.xhtml?v=1`, `${PREFIX}OEBPS/cover`])
  })
})

test("streamedResourceRequest passes the abort signal only when one is given", async () => {
  const inits = []
  const fetcher = async (_url, init) => {
    inits.push(init)
    if (init.signal?.aborted) throw new DOMException("Aborted", "AbortError")
    return new Response("body", { status: 200 })
  }
  const controller = new AbortController()
  const req = streamedResourceRequest(BASE, { fetch: fetcher, signal: controller.signal })
  expect(await req("OEBPS/style.css")).toBe("body")
  controller.abort()
  await expect(req("OEBPS/style.css")).rejects.toThrow("Aborted")
  expect(inits[0].signal).toBe(controller.signal)
  expect(await streamedResourceRequest(BASE, { fetch: fetcher })("OEBPS/style.css")).toBe("body")
  expect("signal" in inits[2]).toBe(false)
})

test("revokeBookBlobs revokes each blob URL from replacements and the archive cache once", () => {
  const revoked = []
  const original = URL.revokeObjectURL
  URL.revokeObjectURL = url => revoked.push(url)
  try {
    revokeBookBlobs(null)
    revokeBookBlobs(undefined)
    revokeBookBlobs({})
    expect(revoked).toEqual([])
    revokeBookBlobs({
      resources: { replacementUrls: ["blob:https://reader.example/a", "https://reader.example/b.png", null, 7, "blob:https://reader.example/c"] },
      archive: { urlCache: { one: "blob:https://reader.example/c", two: "data:image/png;base64,AA", three: "blob:https://reader.example/d", four: {} } }
    })
    expect(revoked).toEqual(["blob:https://reader.example/a", "blob:https://reader.example/c", "blob:https://reader.example/d"])
  } finally {
    URL.revokeObjectURL = original
  }
})
