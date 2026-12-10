import { classicAccountSchema, classicPublicationsSchema, type ClassicAccount, type ReadBoot } from "./contract";

export type AccountAnswer = { kind: "account"; account: ClassicAccount; sentAt: number } | { kind: "signed_out" } | { kind: "unreachable" } | { kind: "unexpected" };

export type PublicationsAnswer = { kind: "publications"; account: string; missing: string[]; publications: unknown[] } | { kind: "signed_out" } | { kind: "unreachable" } | { kind: "unexpected" };

const REQUEST_TIMEOUT_MS = 15_000;
const UNREACHABLE = new Set([502, 503, 504]);
export const MAX_PUBLICATIONS = 50;

type Fetcher = typeof fetch;

async function ask(address: string, fetcher: Fetcher, signal?: AbortSignal): Promise<Response | "unreachable"> {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), REQUEST_TIMEOUT_MS);
  const abort = () => controller.abort();
  signal?.addEventListener("abort", abort);
  try {
    const response = await fetcher(address, { credentials: "same-origin", headers: { Accept: "application/json" }, cache: "no-store", redirect: "manual", signal: controller.signal });
    return UNREACHABLE.has(response.status) ? "unreachable" : response;
  } catch (error) {
    if (signal?.aborted) throw error;
    return "unreachable";
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", abort);
  }
}

function refused(response: Response): boolean {
  return response.type === "opaqueredirect" || response.status === 401 || (response.status >= 300 && response.status < 400);
}

async function body(response: Response): Promise<unknown> {
  return response.json().catch(() => null);
}

export async function fetchAccount(boot: Pick<ReadBoot, "account">, fetcher: Fetcher = fetch, signal?: AbortSignal): Promise<AccountAnswer> {
  const sentAt = Date.now();
  const response = await ask(`${boot.account}?continuity=1`, fetcher, signal);
  if (response === "unreachable") return { kind: "unreachable" };
  if (refused(response)) return { kind: "signed_out" };
  if (!response.ok) return { kind: "unexpected" };
  const parsed = classicAccountSchema.safeParse(await body(response));
  return parsed.success ? { kind: "account", account: parsed.data, sentAt } : { kind: "unexpected" };
}

export async function fetchPublications(boot: Pick<ReadBoot, "publications">, ids: readonly string[], fetcher: Fetcher = fetch, signal?: AbortSignal): Promise<PublicationsAnswer> {
  const wanted = [...new Set(ids)].slice(0, MAX_PUBLICATIONS);
  return publicationsAt(`${boot.publications}?ids=${wanted.join(",")}`, fetcher, signal);
}

export async function fetchReaderPublication(boot: Pick<ReadBoot, "publications">, id: string, fetcher: Fetcher = fetch): Promise<PublicationsAnswer> {
  return publicationsAt(`${boot.publications}?ids=${id}&timeline=1`, fetcher);
}

async function publicationsAt(address: string, fetcher: Fetcher, signal?: AbortSignal): Promise<PublicationsAnswer> {
  const response = await ask(address, fetcher, signal);
  if (response === "unreachable") return { kind: "unreachable" };
  if (refused(response)) return { kind: "signed_out" };
  if (!response.ok) return { kind: "unexpected" };
  const parsed = classicPublicationsSchema.safeParse(await body(response));
  return parsed.success ? { kind: "publications", ...parsed.data } : { kind: "unexpected" };
}

export function setCsrfToken(document: Document, token: string): void {
  const meta = document.querySelector<HTMLMetaElement>('meta[name="csrf-token"]');
  if (meta) meta.content = token;
}
