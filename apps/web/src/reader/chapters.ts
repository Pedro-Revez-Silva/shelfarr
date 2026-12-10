import type { ReaderAsset } from "../contract";

export type Chapter = { title: string | null; start: number; end: number };

export type Segment = { start: number; end: number; chapter: number | null };

const BOUNDARY_TOLERANCE = 0.01;

export function trackChapters(asset: ReaderAsset | undefined, duration: number): Chapter[] {
  const listed = asset?.audio_timeline?.chapters ?? [];
  const limit = Number.isFinite(duration) && duration > 0 ? duration : Number.POSITIVE_INFINITY;
  return listed
    .map((chapter) => ({ title: chapter.title?.trim() || null, start: chapter.start_seconds, end: Math.min(chapter.end_seconds, limit) }))
    .filter((chapter) => chapter.end > chapter.start)
    .sort((left, right) => left.start - right.start);
}

export function chapterAt(chapters: Chapter[], position: number): number | null {
  let found: number | null = null;
  chapters.forEach((chapter, index) => {
    if (chapter.start <= position + BOUNDARY_TOLERANCE && position < chapter.end) found = index;
  });
  return found;
}

export function segmentAt(chapters: Chapter[], position: number, duration: number): Segment {
  const index = chapterAt(chapters, position);
  const chapter = index === null ? undefined : chapters[index];
  if (index === null || !chapter) return { start: 0, end: Number.isFinite(duration) ? Math.max(duration, 0) : 0, chapter: null };
  return { start: chapter.start, end: chapter.end, chapter: index };
}

export function chapterName(chapter: Chapter, index: number): string {
  return chapter.title ?? `Chapter ${index + 1}`;
}

const SHORT_CLOCK = /^(\d+):([0-5]\d)$/;
const LONG_CLOCK = /^(\d+):([0-5]\d):([0-5]\d)$/;

export function parseClock(text: string): number | null {
  const value = text.trim();
  const long = LONG_CLOCK.exec(value);
  if (long) return Number(long[1]) * 3600 + Number(long[2]) * 60 + Number(long[3]);
  const short = SHORT_CLOCK.exec(value);
  if (short) return Number(short[1]) * 60 + Number(short[2]);
  return null;
}

export function bookRemaining(tracks: ReaderAsset[], track: number, position: number, duration: number): number | null {
  const current = Number.isFinite(duration) ? duration : tracks[track]?.audio_timeline?.duration_seconds;
  if (typeof current !== "number") return null;
  let remaining = Math.max(current - position, 0);
  for (const later of tracks.slice(track + 1)) {
    const length = later.audio_timeline?.duration_seconds;
    if (typeof length !== "number") return null;
    remaining += length;
  }
  return remaining;
}
