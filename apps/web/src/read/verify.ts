import type { ClassicAccount } from "./contract";
import { currentMarker, initialDenied, isDenied, recordDenial, type Continuity } from "./continuity";
import { fetchAccount, type AccountAnswer } from "./server";

const ATTEMPTS = 3;

export type VerifiedAnswer = AccountAnswer | { kind: "stale" };

export function echoIsCurrent(continuity: Continuity, account: ClassicAccount): boolean {
  if (!continuity.cookie || account.continuity === undefined) return true;
  return currentMarker(continuity) === account.continuity;
}

export function grantable(continuity: Continuity, account: ClassicAccount, sentAt: number): boolean {
  return !isDenied(continuity, account.continuity, sentAt) && !initialDenied(continuity);
}

export async function verifiedAccount(links: { account: string }, continuity: Continuity, fetcher: typeof fetch = fetch): Promise<VerifiedAnswer> {
  for (let attempt = 0; attempt < ATTEMPTS; attempt++) {
    const dispatched = currentMarker(continuity);
    const answer = await fetchAccount(links, fetcher);
    if (answer.kind === "signed_out") {
      if (currentMarker(continuity) !== dispatched) continue;
      recordDenial(continuity, dispatched);
      return answer;
    }
    if (answer.kind !== "account" || echoIsCurrent(continuity, answer.account)) return answer;
  }
  return { kind: "stale" };
}
