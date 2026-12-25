import { coverStyles, type ReaderAsset, type ReaderPublication } from "../contract";
import { classicPublicationSchema, type ClassicAsset, type ClassicPublication } from "./contract";

export class UnreadablePublication extends Error {}

export function parseClassicPublication(value: unknown): ClassicPublication {
  const parsed = classicPublicationSchema.safeParse(value);
  if (!parsed.success) throw new UnreadablePublication("The server described this book in a way this reader doesn't understand.");
  return parsed.data;
}

function readerAsset(asset: ClassicAsset): ReaderAsset {
  const { content_url: url, page_count: pageCount, reading_order_url: order, read_along: readAlong, audio_timeline: timeline, id, filename, format, media_type, size_bytes, position } = asset;
  const value: ReaderAsset = { id, filename, format, media_type, size_bytes, position, url };
  if (timeline) value.audio_timeline = timeline;
  if (typeof pageCount === "number") value.page_count = pageCount;
  if (order) value.reading_order_url = order;
  if (readAlong) {
    const { files: _files, ...summary } = readAlong;
    value.read_along = summary;
  }
  return value;
}

export function readerPublication(publication: ClassicPublication): ReaderPublication {
  const paired = publication.read_along_audiobook;
  const value: ReaderPublication = {
    id: publication.id,
    title: publication.title,
    author: publication.author || null,
    book_type: publication.book_type,
    content_kind: publication.content_kind ?? "book",
    reading_status: publication.reading_status ?? "unread",
    assets: publication.assets.map(readerAsset),
    other_formats: [],
    progress: publication.progress ?? null,
  };
  if (publication.cover_url) value.cover_url = publication.cover_url;
  const style = coverStyles.find((candidate) => candidate === publication.cover_style);
  if (style) value.cover_style = style;
  if (paired) value.read_along_audiobook = { id: paired.id, title: paired.title, progress: paired.progress ?? null };
  return value;
}
