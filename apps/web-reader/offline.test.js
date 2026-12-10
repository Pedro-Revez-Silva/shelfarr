import { expect, test } from "bun:test"
import { ACCOUNT_LIMIT_BYTES, RESERVE_BYTES, bytesOf, confirmAccount, download, editionOf, formatBytes, getRecord, isRunning, mediaCacheName,
  recordKey, remainingBytes, resume, scopeOf, snapshot, spaceProblem, stateOf, storedBytes, support, verify } from "../../app/javascript/consumer_offline.js"

const listeners = {}
globalThis.self = { location: { origin: "https://reader.example", href: "https://reader.example/shelf/read-offline-worker.js" },
  registration: { scope: "https://reader.example/shelf/read" }, addEventListener: (name, handler) => { listeners[name] = handler },
  SHELFARR_OFFLINE: { version: "v1", shell: "/shelf/read/offline", assets: ["/shelf/assets/consumer-abc.css"] } }
await import("../../app/javascript/consumer_offline_worker.js")
const worker = globalThis.self.ShelfarrOfflineWorker

const asset = (id, size) => ({ id: id.repeat(64), filename: `${id}.mp3`, format: "mp3", media_type: "audio/mpeg", size_bytes: size, position: 0, content_url: `/read/1/assets/${id.repeat(64)}` })
const publication = (...assets) => ({ id: "1", title: "A story", book_type: "audiobook", assets })

test("offline support needs a secure context and the storage APIs", () => {
  const capable = { isSecureContext: true, navigator: { serviceWorker: {} }, caches: {}, indexedDB: {}, ReadableStream, TransformStream }
  expect(support(capable)).toEqual({ ok: true })
  expect(support({ ...capable, isSecureContext: false })).toEqual({ ok: false, reason: "insecure" })
  expect(support({ ...capable, caches: undefined })).toEqual({ ok: false, reason: "unsupported" })
  expect(support({ ...capable, navigator: {} })).toEqual({ ok: false, reason: "unsupported" })
})

test("downloads are keyed by deployment, account and publication", () => {
  const one = scopeOf("https://reader.example/shelf", "1")
  const two = scopeOf("https://reader.example/shelf", "2")
  const root = scopeOf("https://reader.example", "1")
  expect(new Set([mediaCacheName(one), mediaCacheName(two), mediaCacheName(root)]).size).toBe(3)
  expect(recordKey(one, "7")).toBe("https://reader.example/shelf|1|7")
})

test("a snapshot keeps only what the reader needs offline", () => {
  const kept = snapshot({ ...publication(asset("a", 10)), description: "x".repeat(5000), progress_scope: { account: "1", base: "" }, cover_url: "https://example.invalid/cover.jpg", secret: "no" })
  expect(kept.description.length).toBe(2000)
  expect(kept).not.toHaveProperty("secret")
  expect(kept).not.toHaveProperty("cover_url")
  expect(kept.assets[0]).toEqual(asset("a", 10))
})

test("states are ready only when every file of an edition is stored", () => {
  const first = publication(asset("a", 100), asset("b", 300))
  expect(stateOf(null)).toEqual({ kind: "none" })
  expect(stateOf({ publication: null, pending: first, done: [], error: null }, true)).toMatchObject({ kind: "downloading", done: 0, total: 400, update: false })
  const interrupted = stateOf({ publication: null, pending: first, done: [first.assets[0].id], error: null }, false)
  expect(interrupted).toMatchObject({ kind: "paused", done: 100, total: 400, filesDone: 1, files: 2 })
  expect(interrupted.error.kind).toBe("interrupted")
  expect(stateOf({ publication: null, pending: first, done: [], error: { kind: "network" } }).kind).toBe("paused")
  expect(stateOf({ publication: null, pending: first, done: [], error: { kind: "changed" } }).kind).toBe("failed")
  expect(stateOf({ publication: null, pending: first, done: [], error: { kind: "evicted" } }).kind).toBe("failed")
  expect(stateOf({ publication: first, pending: null, done: [] })).toEqual({ kind: "ready", total: 400 })
  const update = stateOf({ publication: first, pending: publication(asset("a", 100), asset("c", 50)), done: [], error: null }, true)
  expect(update).toMatchObject({ kind: "downloading", update: true, total: 150 })
})

test("stored bytes count shared files once and only finished parts of an update", () => {
  const first = publication(asset("a", 100), asset("b", 300))
  const next = publication(asset("a", 100), asset("c", 50))
  expect(storedBytes({ publication: first, pending: next, done: [] })).toBe(400)
  expect(storedBytes({ publication: first, pending: next, done: [asset("a", 0).id, asset("c", 0).id] })).toBe(450)
  expect(remainingBytes({ publication: first, pending: next, done: [asset("a", 0).id] })).toBe(50)
  expect(bytesOf(first)).toBe(400)
  expect(editionOf(first)).not.toBe(editionOf(next))
})

test("downloads stay within the account limit and the browser's quota", () => {
  const big = { key: "k1", publication: publication(asset("a", ACCOUNT_LIMIT_BYTES - 1000)), pending: null, done: [] }
  expect(spaceProblem({ records: [big], currentKey: "k2", needed: 999, quota: null, usage: null })).toBeNull()
  expect(spaceProblem({ records: [big], currentKey: "k2", needed: 1001, quota: null, usage: null })).toContain("up to 8 GB")
  const waiting = { key: "k3", publication: null, pending: publication(asset("b", 2000)), done: [] }
  expect(spaceProblem({ records: [big, waiting], currentKey: "k2", needed: 1, quota: null, usage: null })).toContain("Remove a download")
  expect(spaceProblem({ records: [waiting], currentKey: "k3", needed: 2000, quota: null, usage: null })).toBeNull()
  expect(spaceProblem({ records: [], currentKey: "k", needed: 10, quota: RESERVE_BYTES + 9, usage: 0 })).toContain("free for this browser")
  expect(spaceProblem({ records: [], currentKey: "k", needed: 10, quota: RESERVE_BYTES + 10, usage: 0 })).toBeNull()
})

test("sizes read naturally", () => {
  expect(formatBytes(512)).toBe("512 bytes")
  expect(formatBytes(32_513)).toBe("32.5 KB")
  expect(formatBytes(8_000_000_000)).toBe("8 GB")
  expect(formatBytes(123_400_000)).toBe("123 MB")
})

test("the worker serves single byte ranges like the server", () => {
  expect(worker.parseRange(null, 100)).toBeNull()
  expect(worker.parseRange("bytes=0-9", 100)).toEqual({ start: 0, end: 9 })
  expect(worker.parseRange("bytes=90-", 100)).toEqual({ start: 90, end: 99 })
  expect(worker.parseRange("bytes=-10", 100)).toEqual({ start: 90, end: 99 })
  expect(worker.parseRange("bytes=95-500", 100)).toEqual({ start: 95, end: 99 })
  for (const invalid of ["bytes=100-", "bytes=-0", "bytes=-", "bytes=5-2", "bytes=0-1,4-5", "items=0-1"]) expect(worker.parseRange(invalid, 100)).toBe("invalid")
  expect(worker.parseRange("bytes=0-", 0)).toBe("invalid")
})

test("the worker answers only reader pages, downloaded media and its precached assets under the subpath", () => {
  expect(worker.BASE).toBe("/shelf")
  for (const path of ["/shelf/read", "/shelf/read/", "/shelf/read/12", "/shelf/read/downloads", "/shelf/read/offline"]) expect(worker.PAGE.test(path)).toBe(true)
  for (const path of ["/read", "/shelf/read/12/progress", "/shelf/read/offline/account", "/shelf/read/0", "/shelf/session/new", "/shelf/consumer/connect", "/shelf/read-offline-worker.js"]) expect(worker.PAGE.test(path)).toBe(false)
  expect(worker.MEDIA.test(`/shelf/read/12/assets/${"a".repeat(64)}`)).toBe(true)
  expect(worker.MEDIA.test(`/shelf/read/12/assets/${"a".repeat(64)}/reading_order`)).toBe(true)
  expect(worker.MEDIA.test(`/shelf/read/12/assets/${"a".repeat(64)}/reading_order/x`)).toBe(false)
  const along = `/shelf/read/12/assets/${"a".repeat(64)}/read_along`
  for (const path of [along, `${along}/resources/META-INF/container.xml`, `${along}/resources/OEBPS/audio/narration.mp3`, `${along}/audio/${"b".repeat(64)}`]) expect(worker.MEDIA.test(path)).toBe(true)
  for (const path of [`${along}/x`, `${along}/resources/`, `${along}/audio/b`, `/read/12/assets/${"a".repeat(64)}/read_along`]) expect(worker.MEDIA.test(path)).toBe(false)
  for (const path of [`/read/12/assets/${"a".repeat(64)}`, `/shelf/api/consumer/v1/library/12/assets/${"a".repeat(64)}`, `/shelf/read/12/assets/${"a".repeat(64)}/transfer`]) expect(worker.MEDIA.test(path)).toBe(false)
  expect([...worker.ASSETS]).toEqual(["/shelf/assets/consumer-abc.css"])
})

test("the worker leaves writes, other origins and unlisted routes to the network", () => {
  const answered = []
  const fetch = (url, init = {}) => listeners.fetch({
    request: { url: `https://reader.example${url}`, method: init.method || "GET", mode: init.mode || "cors", headers: new Headers(init.headers || {}) },
    respondWith: response => answered.push([url, response])
  })
  fetch("/shelf/read/1/progress", { method: "PUT" })
  fetch("/shelf/read/offline/account", { headers: { Accept: "application/json" } })
  fetch("/shelf/consumer/connect", { mode: "navigate" })
  fetch("/shelf/session/new", { mode: "navigate" })
  fetch("/shelf/api/consumer/v1/auth/token", { method: "POST" })
  fetch("/shelf/assets/application-123.js")
  listeners.fetch({ request: { url: "https://elsewhere.example/shelf/read", method: "GET", mode: "navigate", headers: new Headers() }, respondWith: () => answered.push("other") })
  expect(answered).toEqual([])
})

test("the worker serves offline media for no-store reader requests and bypasses cache only with the bypass header", async () => {
  const url = `https://reader.example/shelf/read/12/assets/${"a".repeat(64)}`
  const saved = new Response("cached-bytes", { status: 200, headers: { "Content-Type": "application/epub+zip" } })
  const network = new Response("fresh-bytes", { status: 200, headers: { "Content-Type": "application/epub+zip" } })
  const prevFetch = globalThis.fetch
  const prevCaches = globalThis.caches
  const prevIDB = globalThis.indexedDB
  let networkCalls = 0
  globalThis.fetch = async () => { networkCalls += 1; return network.clone() }
  globalThis.caches = {
    match: async (target, opts) => target === url && opts?.cacheName === "shelfarr-offline-media.v1|https://reader.example/shelf|1" ? saved.clone() : undefined
  }
  globalThis.indexedDB = {
    open: () => {
      const req = {}
      queueMicrotask(() => {
        req.result = {
          close() {},
          transaction: () => ({
            objectStore: () => ({
              get: () => {
                const read = {}
                queueMicrotask(() => {
                  read.result = { deployment: "https://reader.example/shelf", account: "1", confirmedAt: Date.now(), maxAgeDays: 30 }
                  read.onsuccess?.()
                })
                return read
              }
            })
          })
        }
        req.onsuccess?.()
      })
      return req
    }
  }
  try {
    let readerPromise
    listeners.fetch({
      request: { url, method: "GET", cache: "no-store", headers: new Headers() },
      respondWith: response => { readerPromise = response }
    })
    expect(await (await readerPromise).text()).toBe("cached-bytes")
    expect(networkCalls).toBe(0)

    let downloaderPromise
    listeners.fetch({
      request: { url, method: "GET", cache: "no-store", headers: new Headers({ "X-Shelfarr-Offline-Bypass": "1" }) },
      respondWith: response => { downloaderPromise = response }
    })
    expect(await (await downloaderPromise).text()).toBe("fresh-bytes")
    expect(networkCalls).toBe(1)
  } finally {
    globalThis.fetch = prevFetch
    globalThis.caches = prevCaches
    globalThis.indexedDB = prevIDB
  }
})

const ORIGIN = "https://reader.example"
const SCOPE = scopeOf(`${ORIGIN}/shelf`, "1")
const BOOK = "e".repeat(64)
const NARRATED = "f".repeat(64)

function fakeIndexedDB() {
  const stores = { accounts: new Map(), downloads: new Map() }
  const keys = { accounts: "deployment", downloads: "key" }
  const db = {
    objectStoreNames: { contains: name => name in stores },
    close() {},
    transaction(name) {
      let pending = 0
      let finished = false
      const tx = { error: null, abort() { if (!finished) { finished = true; setTimeout(() => tx.onabort?.()) } } }
      const settle = () => setTimeout(() => { if (!finished && pending === 0) { finished = true; tx.oncomplete?.() } })
      const ask = compute => {
        pending += 1
        const asked = {}
        queueMicrotask(() => { asked.result = compute(); pending -= 1; asked.onsuccess?.(); settle() })
        return asked
      }
      const data = stores[name]
      tx.objectStore = () => ({
        get: key => ask(() => structuredClone(data.get(key))),
        put: value => ask(() => { data.set(value[keys[name]], structuredClone(value)); return value[keys[name]] }),
        delete: key => ask(() => { data.delete(key) }),
        index: () => ({ getAll: value => ask(() => [...data.values()].filter(row => row.deployment === value).map(row => structuredClone(row))) })
      })
      settle()
      return tx
    }
  }
  return { open: () => { const opening = {}; queueMicrotask(() => { opening.result = db; opening.onsuccess?.() }); return opening } }
}

function fakeCaches() {
  const named = new Map([[`shelfarr-offline-shell.v1|${ORIGIN}/shelf|v1`, new Map()]])
  const cacheOf = entries => ({
    keys: async () => [...entries.keys()].map(url => ({ url })),
    match: async url => {
      const entry = entries.get(String(url))
      return entry ? new Response(entry.bytes.slice(), { status: 200, headers: entry.headers }) : undefined
    },
    put: async (url, response) => {
      const bytes = new Uint8Array(await response.arrayBuffer())
      entries.set(String(url), { bytes, headers: new Headers(response.headers) })
    },
    delete: async url => entries.delete(String(url))
  })
  return {
    entries: name => named.get(name),
    keys: async () => [...named.keys()],
    has: async name => named.has(name),
    open: async name => { if (!named.has(name)) named.set(name, new Map()); return cacheOf(named.get(name)) },
    delete: async name => named.delete(name)
  }
}

const database = fakeIndexedDB()
const storage = fakeCaches()

function readAlongBook(id) {
  const along = `/shelf/read/${id}/assets/${BOOK}/read_along`
  const urls = { manifest: along, one: `${along}/resources/OEBPS/one.xhtml`, style: `${along}/resources/OEBPS/style.css`,
    voice: `${along}/audio/${"c".repeat(64)}`, narrated: `/shelf/read/${id}/assets/${NARRATED}` }
  const publication = generation => ({ id, title: "Narrated", book_type: "ebook", progress_scope: { account: "1", base: "/shelf" },
    assets: [{ id: BOOK, filename: "book.epub", format: "epub", media_type: "application/epub+zip", size_bytes: 100, position: 0, content_url: `/shelf/read/${id}/assets/${BOOK}`,
      read_along: { status: "available", generation, manifest_url: urls.manifest, text_bytes: 30, audio_bytes: 90 } }] })
  const manifest = generation => ({ version: 1, generation, ebook_asset_id: BOOK,
    resources: [{ url: urls.one, size_bytes: 10, media_type: "application/xhtml+xml" }, { url: urls.style, size_bytes: 20, media_type: "text/css" }],
    audio: [{ kind: "generated", url: urls.voice, size_bytes: 40, media_type: "audio/mpeg" },
      { kind: "publication_asset", asset_id: NARRATED, url: urls.narrated, size_bytes: 50, media_type: "audio/mpeg" }] })
  return { key: recordKey(SCOPE, id), urls, publication, manifest }
}

function fakeServer(book) {
  const server = { generation: "g1", failing: new Set(), log: [] }
  const sizes = { [book.urls.one]: 10, [book.urls.style]: 20, [book.urls.voice]: 40 }
  server.fetch = async (url, init) => {
    const path = new URL(url).pathname
    server.log.push({ path, bypass: new Headers(init.headers).get("X-Shelfarr-Offline-Bypass") })
    if (server.failing.has(path)) { server.failing.delete(path); throw new TypeError("network down") }
    if (path === book.urls.manifest) return new Response(JSON.stringify(book.manifest(server.generation)), { status: 200, headers: { "X-Shelfarr-Read-Along": server.generation } })
    if (path === book.urls.narrated) return new Response(new Uint8Array(50), { status: 200, headers: { "Content-Length": "50", ETag: `"${NARRATED}"` } })
    const size = sizes[path]
    if (!size) return new Response("", { status: 404 })
    return new Response(new Uint8Array(size).fill(server.generation === "g1" ? 1 : 2), { status: 200, headers: { "Content-Length": String(size), "X-Shelfarr-Read-Along": server.generation } })
  }
  return server
}

async function offlineWorld(server, work) {
  const saved = { location: globalThis.location, isSecureContext: globalThis.isSecureContext, navigator: globalThis.navigator, caches: globalThis.caches,
    indexedDB: globalThis.indexedDB, fetch: globalThis.fetch, BroadcastChannel: globalThis.BroadcastChannel }
  globalThis.location = { origin: ORIGIN, href: `${ORIGIN}/shelf/read/downloads` }
  globalThis.isSecureContext = true
  globalThis.navigator = { serviceWorker: { register: async () => ({ active: {}, unregister: async () => true }) } }
  globalThis.caches = storage
  globalThis.indexedDB = database
  globalThis.fetch = (url, init) => server.fetch(url, init)
  globalThis.BroadcastChannel = undefined
  try {
    await confirmAccount({ base: "/shelf", account: "1" })
    return await work()
  } finally {
    Object.assign(globalThis, saved)
  }
}

async function idle(key) {
  for (let tries = 0; tries < 2000; tries += 1) {
    if (!await isRunning(key)) return getRecord(key)
    await new Promise(resolve => setTimeout(resolve, 1))
  }
  throw new Error("the download never stopped")
}

const cached = url => storage.entries(mediaCacheName(SCOPE)).get(`${ORIGIN}${url}`)
const fetched = server => server.log.splice(0).map(entry => entry.path)

test("an interrupted read-along update is never ready until every file and the manifest reach the new generation", async () => {
  const book = readAlongBook("21")
  const server = fakeServer(book)
  const { urls } = book
  await offlineWorld(server, async () => {
    await download(book.publication("g1"))
    let record = await idle(book.key)
    expect(editionOf(record.publication)).toBe(`${BOOK}@g1`)
    expect(record.pending).toBeNull()
    expect(await verify(record)).toBe(true)
    expect(cached(urls.manifest).headers.get("X-Shelfarr-Read-Along")).toBe("g1")
    expect(cached(urls.one).headers.get("X-Shelfarr-Read-Along")).toBe("g1")
    expect(cached(urls.narrated).headers.get("X-Shelfarr-Read-Along")).toBeNull()
    expect(fetched(server)).toEqual([urls.manifest, urls.one, urls.style, urls.voice, urls.narrated])

    server.generation = "g2"
    server.failing.add(urls.style)
    await download(book.publication("g2"))
    record = await idle(book.key)
    expect(record.error.kind).toBe("network")
    expect(editionOf(record.pending)).toBe(`${BOOK}@g2`)
    expect(editionOf(record.publication)).toBe(`${BOOK}@g1`)
    expect(stateOf(record)).toMatchObject({ kind: "paused", update: true })
    expect(record.done).toEqual([])
    expect(await verify({ scope: record.scope, publication: record.pending })).toBe(false)
    expect(cached(urls.one).headers.get("X-Shelfarr-Read-Along")).toBe("g2")
    expect(cached(urls.style).headers.get("X-Shelfarr-Read-Along")).toBe("g1")
    expect(cached(urls.manifest).headers.get("X-Shelfarr-Read-Along")).toBe("g1")
    expect(fetched(server)).toEqual([urls.manifest, urls.one, urls.style])

    server.failing.add(urls.voice)
    await resume(book.key)
    record = await idle(book.key)
    expect(record.error.kind).toBe("network")
    expect(record.done).toEqual([])
    expect(await verify({ scope: record.scope, publication: record.pending })).toBe(false)
    expect(fetched(server)).toEqual([urls.manifest, urls.style, urls.voice])

    await resume(book.key)
    record = await idle(book.key)
    expect(record.error).toBeNull()
    expect(record.pending).toBeNull()
    expect(editionOf(record.publication)).toBe(`${BOOK}@g2`)
    expect(stateOf(record).kind).toBe("ready")
    expect(await verify(record)).toBe(true)
    expect(fetched(server)).toEqual([urls.manifest, urls.voice])
    for (const url of [urls.manifest, urls.one, urls.style, urls.voice]) expect([url, cached(url).headers.get("X-Shelfarr-Read-Along")]).toEqual([url, "g2"])
    expect(cached(urls.style).bytes[0]).toBe(2)
  })
})

test("a download interrupted at the same generation resumes without fetching files it already holds", async () => {
  const book = readAlongBook("22")
  const server = fakeServer(book)
  const { urls } = book
  await offlineWorld(server, async () => {
    server.failing.add(urls.narrated)
    await download(book.publication("g1"))
    let record = await idle(book.key)
    expect(record.error.kind).toBe("network")
    expect(stateOf(record)).toMatchObject({ kind: "paused", update: false })
    expect(await verify({ scope: record.scope, publication: record.pending })).toBe(false)
    expect(fetched(server)).toEqual([urls.manifest, urls.one, urls.style, urls.voice, urls.narrated])

    await resume(book.key)
    record = await idle(book.key)
    expect(record.pending).toBeNull()
    expect(await verify(record)).toBe(true)
    expect(fetched(server)).toEqual([urls.manifest, urls.narrated])

    await download(book.publication("g1"))
    record = await idle(book.key)
    expect(record.pending).toBeNull()
    expect(fetched(server)).toEqual([])
  })
})

test("a manifest cached before generations were recorded is checked by the generation inside it", async () => {
  const book = readAlongBook("23")
  const server = fakeServer(book)
  const { urls } = book
  await offlineWorld(server, async () => {
    await download(book.publication("g1"))
    const record = await idle(book.key)
    const entries = storage.entries(mediaCacheName(SCOPE))
    const legacy = text => entries.set(`${ORIGIN}${urls.manifest}`, { bytes: new TextEncoder().encode(text), headers: new Headers({ "Content-Type": "application/json" }) })
    legacy(JSON.stringify(book.manifest("g1")))
    expect(await verify(record)).toBe(true)
    legacy(JSON.stringify(book.manifest("g0")))
    expect(await verify(record)).toBe(false)
    legacy(JSON.stringify({ version: 1 }))
    expect(await verify(record)).toBe(false)
    legacy("not json")
    expect(await verify(record)).toBe(false)
    entries.set(`${ORIGIN}${urls.manifest}`, { bytes: new TextEncoder().encode(JSON.stringify(book.manifest("g1"))), headers: new Headers({ "X-Shelfarr-Read-Along": "g0" }) })
    expect(await verify(record)).toBe(false)
    entries.delete(`${ORIGIN}${urls.manifest}`)
    expect(await verify(record)).toBe(false)
  })
})

test("every offline download request asks the worker to bypass its cache", async () => {
  const pages = "d".repeat(64)
  const comic = { id: "24", title: "Pictures", book_type: "ebook", progress_scope: { account: "1", base: "/shelf" },
    assets: [{ id: pages, filename: "pictures.cbz", format: "cbz", media_type: "application/vnd.comicbook+zip", size_bytes: 30, position: 0,
      content_url: `/shelf/read/24/assets/${pages}`, page_count: 2, reading_order_url: `/shelf/read/24/assets/${pages}/reading_order` }] }
  const book = readAlongBook("25")
  const server = fakeServer(book)
  const narrated = server.fetch
  server.fetch = async (url, init) => {
    const path = new URL(url).pathname
    if (path === comic.assets[0].content_url) {
      server.log.push({ path, bypass: new Headers(init.headers).get("X-Shelfarr-Offline-Bypass") })
      return new Response(new Uint8Array(30), { status: 200, headers: { "Content-Length": "30", ETag: `"${pages}"` } })
    }
    if (path === comic.assets[0].reading_order_url) {
      server.log.push({ path, bypass: new Headers(init.headers).get("X-Shelfarr-Offline-Bypass") })
      return new Response(JSON.stringify({ asset_id: pages, format: "cbz", items: [{ href: "1.png" }, { href: "2.png" }] }), { status: 200 })
    }
    return narrated(url, init)
  }
  await offlineWorld(server, async () => {
    await download(comic)
    expect((await idle(recordKey(SCOPE, "24"))).pending).toBeNull()
    await download(book.publication("g1"))
    expect((await idle(book.key)).pending).toBeNull()
    const log = server.log.splice(0)
    expect(log.map(entry => entry.path)).toEqual([comic.assets[0].content_url, comic.assets[0].reading_order_url, book.urls.manifest, book.urls.one, book.urls.style, book.urls.voice, book.urls.narrated])
    expect(log.every(entry => entry.bypass === "1")).toBe(true)
  })
})
