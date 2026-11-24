import { z } from "zod";
import { catalogueItemSchema, requestOptionsSchema } from "../contract";
import { isHardcoverPage } from "../connections/hardcover/contract";

const identifier = z.string().regex(/^[1-9]\d{0,18}$/);
const timestamp = z.iso.datetime({ offset: true });
const day = z.iso.date();
const hardcoverPage = z.string().refine(isHardcoverPage, "Expected a page on hardcover.app");
const httpsUrl = z.string().refine((value) => URL.canParse(value) && new URL(value).protocol === "https:", "Expected an https address");
const bookTypes = ["ebook", "audiobook"] as const;

export const shelfViews = ["trending", "new", "upcoming", "genre"] as const;
export type ShelfView = (typeof shelfViews)[number];
export const followingFilters = ["all", "new", "upcoming", "requested", "attention", "not_requested"] as const;
export type FollowingFilter = (typeof followingFilters)[number];
export const followKinds = ["want_to_read", "list", "author"] as const;
export type FollowKind = (typeof followKinds)[number];
export const followStatuses = ["draft", "active", "paused"] as const;

const page = z.number().int().positive();
const following = z.object({ id: identifier, status: z.enum(followStatuses) }).nullable();

export const browseBookSchema = catalogueItemSchema.extend({ released: day.nullable() });
export type BrowseBook = z.infer<typeof browseBookSchema>;

const browseEnvelope = { account: identifier, page };
const bookEnvelope = { ...browseEnvelope, request_options: requestOptionsSchema };

export const shelfSchema = z.object({
  ...bookEnvelope,
  view: z.enum(shelfViews),
  period: z.string(),
  genre: z.string().nullable(),
  has_more: z.boolean(),
  items: z.array(browseBookSchema),
  periods: z.array(z.object({ id: z.string(), label: z.string() })),
  genres: z.array(z.string()),
});
export type Shelf = z.infer<typeof shelfSchema>;

export const listSummarySchema = z.object({
  id: identifier,
  name: z.string(),
  owner: z.string().nullable(),
  description: z.string().nullable(),
  books: z.number().int().nonnegative(),
  likes: z.number().int().nonnegative(),
  public: z.boolean().nullable(),
  hardcover_url: hardcoverPage.nullable(),
});
export type ListSummary = z.infer<typeof listSummarySchema>;

export const listsSchema = z.object({ ...browseEnvelope, query: z.string().nullable(), has_more: z.boolean(), lists: z.array(listSummarySchema) });
export type Lists = z.infer<typeof listsSchema>;

export const listSchema = z.object({ ...bookEnvelope, list: listSummarySchema, has_more: z.boolean(), items: z.array(browseBookSchema), following });
export type ListAnswer = z.infer<typeof listSchema>;

export const authorSummarySchema = z.object({
  id: identifier,
  name: z.string(),
  bio: z.string().nullable(),
  books: z.number().int().nonnegative().nullable(),
  image: httpsUrl.nullable(),
  top_titles: z.array(z.string()),
  hardcover_url: hardcoverPage.nullable(),
});
export type AuthorSummary = z.infer<typeof authorSummarySchema>;

export const authorsSchema = z.object({ ...browseEnvelope, query: z.string().nullable(), has_more: z.boolean(), authors: z.array(authorSummarySchema) });
export type Authors = z.infer<typeof authorsSchema>;

const hiddenSchema = z.array(z.object({ reason: z.string(), count: z.number().int().positive() }));

export const authorSchema = z.union([
  z.object({ ...browseEnvelope, moved_to: identifier }),
  z.object({ ...bookEnvelope, author: authorSummarySchema, items: z.array(browseBookSchema), hidden: hiddenSchema, truncated: z.boolean(), following }),
]);
export type AuthorAnswer = z.infer<typeof authorSchema>;

export const followSummarySchema = z.object({
  id: identifier,
  kind: z.enum(followKinds),
  title: z.string(),
  owner: z.string().nullable(),
  status: z.enum(followStatuses),
  pause_reason: z.string().nullable(),
  automatic: z.boolean(),
  book_types: z.array(z.enum(bookTypes)),
  snapshot: z.enum(["pending", "loading", "ready", "failed"]),
  problem: z.string().nullable(),
  catching_up: z.boolean(),
  checked_at: timestamp.nullable(),
  version: z.string().regex(/^[0-9a-f]{24}$/),
});
export type FollowSummary = z.infer<typeof followSummarySchema>;

const countsSchema = z.object({ pending: z.number().int(), upcoming: z.number().int(), queued: z.number().int(), requested: z.number().int(), failed: z.number().int() });

export const followingSchema = z.object({
  account: identifier,
  connection: z.object({ state: z.enum(["none", "active", "needs_reconnecting"]), username: z.string().nullable() }),
  catalogue: z.boolean(),
  yours: z
    .object({
      want_to_read: z.object({ following }),
      lists: z.array(listSummarySchema.extend({ following })),
      problem: z.enum(["rate_limited", "unavailable"]).nullable(),
    })
    .nullable(),
  subscriptions: z.array(followSummarySchema.extend({ counts: countsSchema })),
});
export type Following = z.infer<typeof followingSchema>;

export const itemStates = ["known", "pending", "queued", "requested", "upcoming", "failed", "ignored"] as const;
export type ItemState = (typeof itemStates)[number];
export const itemChanges = ["retry", "ignore", "restore"] as const;
export type ItemChange = (typeof itemChanges)[number];

export const followItemSchema = z.object({
  id: identifier,
  book: catalogueItemSchema.shape.book,
  title: z.string(),
  author: z.string().nullable(),
  series: z.string().nullable(),
  series_position: z.string().nullable(),
  cover: catalogueItemSchema.shape.cover,
  state: z.enum(itemStates),
  wanted: z.boolean(),
  released: day.nullable(),
  unreleased: z.boolean(),
  year: z.number().int().nullable(),
  problem: z.string().nullable(),
  retrying: z.boolean(),
  resolution: z.string().nullable(),
  selectable: z.boolean(),
  actions: z.array(z.enum(itemChanges)),
  formats: catalogueItemSchema.shape.formats,
});
export type FollowItem = z.infer<typeof followItemSchema>;

export const followDetailSchema = z.object({
  account: identifier,
  subscription: followSummarySchema.extend({
    image: httpsUrl.nullable(),
    hardcover_url: hardcoverPage.nullable(),
    truncated: z.boolean(),
    entries_seen: z.number().int().nonnegative(),
    hidden: hiddenSchema,
    automatic_limit: z.number().int().positive(),
  }),
  filter: z.enum(followingFilters),
  counts: z.record(z.enum(followingFilters), z.number().int().nonnegative()),
  page,
  pages: page,
  total: z.number().int().nonnegative(),
  formats: z.array(z.enum(bookTypes)),
  items: z.array(followItemSchema),
  every_released: z.object({ item_ids: z.array(identifier).max(1000), limit: z.number().int().positive(), capped: z.boolean() }),
});
export type FollowDetail = z.infer<typeof followDetailSchema>;

export const followStartSchema = z.object({ account: identifier, subscription: followSummarySchema, existing: z.boolean() });
export type FollowStart = z.infer<typeof followStartSchema>;

export const followWriteSchema = z.object({
  account: identifier,
  subscription: followSummarySchema.optional(),
  notice: z.string().optional(),
  outcome: z.enum(["paused", "loading", "recent", "checking"]).optional(),
});
export type FollowWrite = z.infer<typeof followWriteSchema>;

export const browseSearchSchema = z.object({
  q: z.string().max(100).optional().catch(undefined),
  page: z.string().regex(/^[1-9]\d{0,2}$/).optional().catch(undefined),
});
export type BrowseSearch = z.infer<typeof browseSearchSchema>;

export const shelfSearchSchema = z.object({
  shelf: z.enum(shelfViews).optional().catch(undefined),
  period: z.string().max(20).optional().catch(undefined),
  genre: z.string().max(60).optional().catch(undefined),
  page: z.string().regex(/^[1-9]\d{0,2}$/).optional().catch(undefined),
});

export const followSearchSchema = z.object({
  filter: z.enum(followingFilters).optional().catch(undefined),
  page: z.string().regex(/^[1-9]\d{0,2}$/).optional().catch(undefined),
});
export type FollowSearch = z.infer<typeof followSearchSchema>;
