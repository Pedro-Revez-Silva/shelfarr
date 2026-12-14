import { z } from "zod";
import { httpsUrl, pageEngineSchema, readAlongSummarySchema, readerAssetSchema, storedProgressSchema } from "../contract";

const sitePath = z.string().regex(/^\/(?!\/)/, "Expected a path on this server");
const identifier = z.string().regex(/^[1-9]\d{0,18}$/);
const assetIdentifier = z.string().min(1).max(128);

export const readBootSchema = z.object({
  version: z.literal(1),
  runtime: z.literal("read"),
  base: z.string().regex(/^(?:\/[^/]+)*$/),
  library: sitePath,
  downloads: sitePath,
  account: sitePath,
  publications: sitePath,
  sign_in: sitePath,
  mount: sitePath,
  api: sitePath,
  preview_downloads: sitePath,
  reader_engine: sitePath,
  page_engine: pageEngineSchema.optional(),
  continuity_cookie: z.string().regex(/^[A-Za-z0-9_]{1,64}$/).optional(),
});
export type ReadBoot = z.infer<typeof readBootSchema>;

export const classicAccountSchema = z.object({
  account: identifier,
  csrf_token: z.string().min(1),
  session_max_age_days: z.number().int().positive(),
  continuity: z.string().min(1).max(128).optional(),
  offline_expires_in: z.number().int().nonnegative().optional(),
});
export type ClassicAccount = z.infer<typeof classicAccountSchema>;

const classicReadAlongSchema = readAlongSummarySchema.extend({ files: z.array(z.object({ url: sitePath, size_bytes: z.number().int().nonnegative() })).optional() });

export const classicAssetSchema = z.object({
  id: assetIdentifier,
  filename: z.string(),
  format: z.string(),
  media_type: z.string(),
  size_bytes: z.number().int().nonnegative(),
  position: z.number().int().nonnegative(),
  content_url: sitePath,
  page_count: z.number().int().positive().nullable().optional(),
  reading_order_url: sitePath.optional(),
  read_along: classicReadAlongSchema.optional(),
  audio_timeline: readerAssetSchema.shape.audio_timeline,
});
export type ClassicAsset = z.infer<typeof classicAssetSchema>;

const pairedAudiobookSchema = z.object({ id: identifier, title: z.string(), progress_url: sitePath, progress: storedProgressSchema.nullable().optional() });

export const classicPublicationSchema = z.object({
  id: z.union([identifier, z.number().int().positive().transform(String)]),
  title: z.string(),
  author: z.string().nullable().optional(),
  description: z.string().nullable().optional(),
  book_type: z.enum(["ebook", "audiobook"]),
  content_kind: z.enum(["book", "graphic"]).nullable().optional(),
  reading_status: z.enum(["unread", "in_progress", "finished"]).nullable().optional(),
  progress: storedProgressSchema.nullable().optional(),
  progress_url: sitePath,
  progress_scope: z.object({ account: identifier, base: z.string() }),
  cover_style: z.string().optional(),
  cover_url: httpsUrl.nullable().optional().catch(undefined),
  assets: z.array(classicAssetSchema),
  offline: z.object({ supported: z.boolean() }).optional(),
  read_along_audiobook: pairedAudiobookSchema.optional(),
});
export type ClassicPublication = z.infer<typeof classicPublicationSchema>;

export const classicPublicationsSchema = z.object({
  account: identifier,
  missing: z.array(z.string()),
  publications: z.array(z.unknown()),
});
