import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { useMemo } from "react";
import { failureKind } from "../api/errors";
import { useServices } from "../services";
import * as api from "./api";
import type { FollowDetail, FollowingFilter, FollowKind } from "./contract";

const LOADING_POLL_MS = 3_000;

export function useBrowseKeys() {
  const { keys } = useServices();
  return useMemo(() => {
    const root = [...keys.root, "hardcover-browse"] as const;
    const follows = [...keys.root, "following"] as const;
    return {
      root,
      follows,
      shelf: (choice: api.ShelfChoice) => [...root, "shelf", choice.view ?? "", choice.period ?? "", choice.genre ?? "", choice.page ?? "1"] as const,
      lists: (q: string | undefined, page: string | undefined) => [...root, "lists", q ?? "", page ?? "1"] as const,
      list: (id: string, page: string | undefined) => [...root, "list", id, page ?? "1"] as const,
      authors: (q: string | undefined, page: string | undefined) => [...root, "authors", q ?? "", page ?? "1"] as const,
      author: (id: string) => [...root, "author", id] as const,
      following: [...follows, "index"] as const,
      detail: (id: string, filter: FollowingFilter | undefined, page: string | undefined) => [...follows, "detail", id, filter ?? "", page ?? "1"] as const,
      detailAll: (id: string) => [...follows, "detail", id] as const,
    };
  }, [keys]);
}

function keepTrying(count: number, error: unknown): boolean {
  const kind = failureKind(error);
  return (kind === "network" || kind === "server") && count < 2;
}

const browseQuery = { staleTime: 5 * 60_000, retry: keepTrying, refetchOnWindowFocus: false } as const;

export function useShelf(choice: api.ShelfChoice) {
  const { api: client } = useServices();
  return useQuery({ queryKey: useBrowseKeys().shelf(choice), queryFn: ({ signal }) => api.shelf(client, choice, signal), ...browseQuery });
}

export function useLists(q: string | undefined, page: string | undefined) {
  const { api: client } = useServices();
  return useQuery({ queryKey: useBrowseKeys().lists(q, page), queryFn: ({ signal }) => api.lists(client, q, page, signal), ...browseQuery });
}

export function useList(id: string, page: string | undefined) {
  const { api: client } = useServices();
  return useQuery({ queryKey: useBrowseKeys().list(id, page), queryFn: ({ signal }) => api.list(client, id, page, signal), ...browseQuery, staleTime: 30_000 });
}

export function useAuthors(q: string | undefined, page: string | undefined) {
  const { api: client } = useServices();
  return useQuery({ queryKey: useBrowseKeys().authors(q, page), queryFn: ({ signal }) => api.authors(client, q, page, signal), enabled: q !== undefined, ...browseQuery });
}

export function useAuthor(id: string) {
  const { api: client } = useServices();
  return useQuery({ queryKey: useBrowseKeys().author(id), queryFn: ({ signal }) => api.author(client, id, signal), ...browseQuery, staleTime: 30_000 });
}

export function useFollowing() {
  const { api: client } = useServices();
  return useQuery({ queryKey: useBrowseKeys().following, queryFn: ({ signal }) => api.following(client, signal), staleTime: 0, retry: keepTrying, refetchOnWindowFocus: true });
}

function stillLoading(detail: FollowDetail | undefined): boolean {
  return detail?.subscription.snapshot === "pending" || detail?.subscription.snapshot === "loading";
}

export function useFollowDetail(id: string, filter: FollowingFilter | undefined, page: string | undefined) {
  const { api: client } = useServices();
  return useQuery({
    queryKey: useBrowseKeys().detail(id, filter, page),
    queryFn: ({ signal }) => api.followDetail(client, id, filter, page, signal),
    staleTime: 0,
    retry: keepTrying,
    refetchOnWindowFocus: true,
    refetchInterval: ({ state }) => (stillLoading(state.data) ? LOADING_POLL_MS : false),
  });
}

function useAfterFollowWrite() {
  const { guard, keys } = useServices();
  const browse = useBrowseKeys();
  const client = useQueryClient();
  return () => {
    if (!guard.isActive()) return;
    for (const queryKey of [browse.follows, browse.root, keys.requestsAll, keys.catalogueAll]) void client.invalidateQueries({ queryKey });
  };
}

export function useFollow() {
  const { api: client } = useServices();
  const settled = useAfterFollowWrite();
  return useMutation({ mutationFn: ({ kind, targetId }: { kind: FollowKind; targetId: string | null }) => api.follow(client, kind, targetId), onSettled: settled });
}

export function useFollowChange(id: string) {
  const { api: client } = useServices();
  const settled = useAfterFollowWrite();
  return useMutation({ mutationKey: ["follow-change", id], mutationFn: (change: api.FollowChange) => api.change(client, id, change), onSettled: settled });
}
