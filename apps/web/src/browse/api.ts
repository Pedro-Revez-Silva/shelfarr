import type { ApiClient } from "../api/client";
import {
  authorSchema,
  authorsSchema,
  followDetailSchema,
  followingSchema,
  followStartSchema,
  followWriteSchema,
  listSchema,
  listsSchema,
  shelfSchema,
  type AuthorAnswer,
  type Authors,
  type FollowDetail,
  type Following,
  type FollowingFilter,
  type FollowKind,
  type FollowStart,
  type FollowWrite,
  type ItemChange,
  type ListAnswer,
  type Lists,
  type Shelf,
} from "./contract";

const account = (value: { account: string }) => value.account;

function path(base: string, params: Record<string, string | undefined>): string {
  const query = new URLSearchParams();
  for (const [key, value] of Object.entries(params)) if (value !== undefined && value !== "") query.set(key, value);
  const text = query.toString();
  return text ? `${base}?${text}` : base;
}

export type ShelfChoice = { view?: string | undefined; period?: string | undefined; genre?: string | undefined; page?: string | undefined };

export function shelf(api: ApiClient, choice: ShelfChoice, signal?: AbortSignal): Promise<Shelf> {
  return api.request({ path: path("/find/shelves", choice), schema: shelfSchema, signal, account });
}

export function lists(api: ApiClient, q: string | undefined, page: string | undefined, signal?: AbortSignal): Promise<Lists> {
  return api.request({ path: path("/find/lists", { q, page }), schema: listsSchema, signal, account });
}

export function list(api: ApiClient, id: string, page: string | undefined, signal?: AbortSignal): Promise<ListAnswer> {
  return api.request({ path: path(`/find/lists/${encodeURIComponent(id)}`, { page }), schema: listSchema, signal, account });
}

export function authors(api: ApiClient, q: string | undefined, page: string | undefined, signal?: AbortSignal): Promise<Authors> {
  return api.request({ path: path("/find/authors", { q, page }), schema: authorsSchema, signal, account });
}

export function author(api: ApiClient, id: string, signal?: AbortSignal): Promise<AuthorAnswer> {
  return api.request({ path: `/find/authors/${encodeURIComponent(id)}`, schema: authorSchema, signal, account });
}

export function following(api: ApiClient, signal?: AbortSignal): Promise<Following> {
  return api.request({ path: "/following", schema: followingSchema, signal, account });
}

export function follow(api: ApiClient, kind: FollowKind, targetId: string | null): Promise<FollowStart> {
  return api.request({ path: "/following", method: "POST", body: { kind, target_id: targetId }, schema: followStartSchema, account });
}

export function followDetail(api: ApiClient, id: string, filter: FollowingFilter | undefined, page: string | undefined, signal?: AbortSignal): Promise<FollowDetail> {
  return api.request({ path: path(`/following/${encodeURIComponent(id)}`, { filter, page }), schema: followDetailSchema, signal, account });
}

export type FollowChange =
  | { kind: "confirm"; book_types: string[]; automatic: boolean; item_ids: string[]; released_only: boolean; version: string }
  | { kind: "settings"; book_types: string[]; automatic: boolean }
  | { kind: "request"; book_types: string[]; item_ids: string[]; released_only: boolean }
  | { kind: "check" | "pause" | "resume" | "stop" }
  | { kind: "item"; itemId: string; change: ItemChange };

export function change(api: ApiClient, id: string, change: FollowChange): Promise<FollowWrite> {
  const root = `/following/${encodeURIComponent(id)}`;
  switch (change.kind) {
    case "confirm":
      return api.request({ path: `${root}/confirm`, method: "POST", body: { book_types: change.book_types, automatic: change.automatic, item_ids: change.item_ids, released_only: change.released_only, version: change.version }, schema: followWriteSchema, account });
    case "settings":
      return api.request({ path: `${root}/settings`, method: "PUT", body: { book_types: change.book_types, automatic: change.automatic }, schema: followWriteSchema, account });
    case "request":
      return api.request({ path: `${root}/request`, method: "POST", body: { book_types: change.book_types, item_ids: change.item_ids, released_only: change.released_only }, schema: followWriteSchema, account });
    case "item":
      return api.request({ path: `${root}/items/${encodeURIComponent(change.itemId)}`, method: "POST", body: { change: change.change }, schema: followWriteSchema, account });
    default:
      return api.request({ path: `${root}/${change.kind}`, method: "POST", body: {}, schema: followWriteSchema, account });
  }
}
