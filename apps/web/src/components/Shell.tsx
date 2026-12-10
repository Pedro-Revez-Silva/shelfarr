import { Link, Outlet, useLocation } from "@tanstack/react-router";
import { useEffect, useState } from "react";
import { useGuardState, useServices } from "../services";
import { useSession } from "../queries";
import { AccountBar } from "./AccountBar";
import { NotificationBell, PrimaryNavigation } from "./Navigation";
import { LockedScreen } from "./LockedScreen";
import { useAccountRevalidation } from "../revalidation";
import { SignOutButton } from "../go/SignOutButton";
import { useOffline } from "../offline/context";

export function Shell() {
  const guard = useGuardState();
  const { boot } = useServices();

  if (guard.status !== "active") {
    return <LockedScreen reason={guard.status} classicLibrary={boot.read ? null : boot.classic_library} />;
  }

  return <ActiveShell />;
}

function SignInWarning({ text }: { text: string }) {
  const pathname = useLocation({ select: (location) => location.pathname });
  const [shownOn, setShownOn] = useState<string | null>(pathname);
  const [regionReady, setRegionReady] = useState(false);
  useEffect(() => setRegionReady(true), []);
  useEffect(() => {
    if (shownOn !== null && pathname !== shownOn) setShownOn(null);
  }, [pathname, shownOn]);
  if (pathname !== shownOn) return null;
  return <div role="status">{regionReady ? <p className="notice">{text}</p> : null}</div>;
}

function ActiveShell() {
  const session = useSession();
  const { mode, boot } = useServices();
  useAccountRevalidation();
  const go = mode === "go";
  const offline = useOffline();

  return (
    <div className="shell">
      <a className="skip-link" href="#main">
        Skip to content
      </a>
      <header className="shell-header">
        <div className="brand">
          <Link to="/library" className="wordmark" aria-label="Shelfarr library">
            <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true" focusable="false">
              <path d="M4 4h5v16H4zM10 7h4v13h-4zM16 4l4-1 3 16-4 1z" />
            </svg>
            shelfarr
          </Link>
          {go ? <span className="preview-badge">Experimental server</span> : boot.beta_label ? <span className="preview-badge" title={boot.beta_label} data-release-badge>Beta</span> : null}
        </div>
        <AccountBar session={session.data} loading={session.isPending} />
        <NotificationBell session={session.data} />
        {go ? <SignOutButton /> : null}
        <PrimaryNavigation session={session.data} />
      </header>
      <main id="main" className="shell-main">
        {go ? (
          <p className="pilot-note" role="note">
            {offline
              ? "This experimental server lets you browse your library, read EPUBs and listen to audiobooks while online, set reading status, and save EPUBs for offline reading in this browser. PDFs, comics and audiobooks can't be saved for offline use here yet."
              : "This experimental server lets you browse your library, read EPUBs and listen to audiobooks while online, and set reading status. PDFs, comics, downloads and offline reading are not available here yet."}
          </p>
        ) : null}
        {boot.sign_in_warning ? <SignInWarning text={boot.sign_in_warning} /> : null}
        <Outlet />
      </main>
    </div>
  );
}
