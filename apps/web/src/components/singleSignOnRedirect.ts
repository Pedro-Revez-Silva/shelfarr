const HANDOFF = /\/auth\/oidc\/link$/;

export function isSingleSignOnHandoff(page: string, current: string): boolean {
  try {
    const target = new URL(page, current);
    return target.origin !== "null" && target.origin === new URL(current).origin && HANDOFF.test(target.pathname);
  } catch {
    return false;
  }
}

export const singleSignOnRedirect = {
  leave(page: string): boolean {
    if (!isSingleSignOnHandoff(page, window.location.href)) return false;
    window.location.assign(page);
    return true;
  },
};
