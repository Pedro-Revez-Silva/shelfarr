import { expect, test } from "bun:test"
import { insideStreamBase, streamedResourceRequest } from "../../app/javascript/consumer_epub_places.js"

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
