import { crc32 as zlibCrc32, deflateRawSync } from "node:zlib";
import type { ReaderAsset } from "../src/contract";
import { ACCOUNT } from "./helpers";

export const ID = "c".repeat(64);
export const ORDER = `/sub/preview/api/v1/library/9/assets/${ID}/reading_order`;
export const MEDIA = `/sub/preview/api/v1/accounts/${ACCOUNT}/library/9/assets/${ID}`;
export const NAMES = ["página 1.png", "página 2.png", "página 10.png", "日本/二.png"];
const encoder = new TextEncoder();

function png(width: number, height: number, seed: number): Uint8Array {
  const bytes = new Uint8Array(64).fill(seed);
  bytes.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]);
  const view = new DataView(bytes.buffer);
  view.setUint32(16, width);
  view.setUint32(20, height);
  return bytes;
}

function href(name: Uint8Array): string {
  return [...name].map((byte) => (/[A-Za-z0-9\-._~/]/.test(String.fromCharCode(byte)) ? String.fromCharCode(byte) : `%${byte.toString(16).toUpperCase().padStart(2, "0")}`)).join("");
}

export function comic(options: { damage?: number } = {}) {
  const parts: Uint8Array[] = [];
  const items: Record<string, unknown>[] = [];
  let offset = 0;
  NAMES.forEach((text, index) => {
    const data = png(40, 60, index + 1);
    const name = encoder.encode(text);
    const compressed = new Uint8Array(deflateRawSync(data));
    const header = new Uint8Array(30);
    const view = new DataView(header.buffer);
    view.setUint32(0, 0x04034b50, true);
    view.setUint16(4, 20, true);
    view.setUint16(6, 0x0800, true);
    view.setUint16(8, 8, true);
    view.setUint32(14, zlibCrc32(data), true);
    view.setUint32(18, compressed.length, true);
    view.setUint32(22, data.length, true);
    view.setUint16(26, name.length, true);
    items.push({ position: index + 1, href: href(name), media_type: "image/png", size_bytes: data.length, compressed_size: compressed.length, compression_method: 8, local_header_offset: offset, crc32: options.damage === index + 1 ? "00000000" : zlibCrc32(data).toString(16).padStart(8, "0") });
    parts.push(header, name, compressed);
    offset += 30 + name.length + compressed.length;
  });
  const bytes = new Uint8Array(offset);
  let cursor = 0;
  for (const part of parts) {
    bytes.set(part, cursor);
    cursor += part.length;
  }
  const asset: ReaderAsset & { format: "cbz" } = { id: ID, filename: "Harbor.cbz", format: "cbz", media_type: "application/vnd.comicbook+zip", size_bytes: bytes.length, position: 0, url: MEDIA, page_count: items.length, reading_order_url: ORDER };
  return { bytes, items, asset };
}

type Seen = { url: string; headers: Headers; signal: AbortSignal | null | undefined };

export function server(book: ReturnType<typeof comic>, options: { status?: number; error?: string; account?: string } = {}) {
  const seen: Seen[] = [];
  const gates: (() => void)[] = [];
  let holding = false;
  const fetcher = async (url: string, init: RequestInit): Promise<Response> => {
    const headers = new Headers(init.headers);
    seen.push({ url, headers, signal: init.signal });
    if (options.status) return new Response(JSON.stringify({ error: options.error }), { status: options.status, headers: { "Content-Type": "application/json" } });
    if (url === ORDER) return Response.json({ account: options.account ?? ACCOUNT, asset_id: ID, format: "cbz", items: book.items });
    if (holding) await new Promise<void>((resolve) => gates.push(resolve));
    const [, start, end] = /^bytes=(\d+)-(\d+)$/.exec(headers.get("Range") ?? "") ?? [];
    const first = Number(start);
    const last = Math.min(Number(end), book.bytes.length - 1);
    return new Response(book.bytes.slice(first, last + 1), { status: 206, headers: { ETag: `"${ID}"`, "Content-Range": `bytes ${first}-${last}/${book.bytes.length}` } });
  };
  return {
    seen,
    fetcher,
    hold: () => {
      holding = true;
    },
    release: () => {
      holding = false;
      for (const gate of gates.splice(0)) gate();
    },
  };
}
