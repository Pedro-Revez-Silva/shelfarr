import { useState, useSyncExternalStore } from "react";
import { install } from "./classic";

type Outcome = "accepted" | "dismissed" | "unavailable" | "installed" | null;

const OUTCOMES: Record<Exclude<Outcome, null>, string> = {
  accepted: "Your browser is adding Shelfarr to this device.",
  dismissed: "Shelfarr wasn't installed. You can add it later from here or from your browser's menu.",
  installed: "Shelfarr is installed. Open it from your home screen or app list.",
  unavailable: "Your browser didn't open its install window. Use the steps below instead.",
};

function snapshot(): string {
  return `${install.installOffered()}|${install.installedDuringThisVisit()}`;
}

export function InstallApp() {
  useSyncExternalStore(install.subscribe, snapshot, snapshot);
  const [asked, setAsked] = useState<Outcome>(null);
  const standalone = install.runningAsInstalledApp();
  const outcome: Outcome = install.installedDuringThisVisit() ? "installed" : asked;
  const installed = outcome === "installed";
  const ask = async () => setAsked(await install.askToInstall());
  return (
    <section id="home-screen" className="downloads-elsewhere read-install" aria-labelledby="home-screen-heading">
      <h2 id="home-screen-heading">Shelfarr on your home screen</h2>
      <p>Open your library from its own icon, in a window without the browser's address bar.</p>
      {standalone ? <p>You're using Shelfarr from your home screen.</p> : null}
      {!standalone && !installed && install.installOffered() ? (
        <p className="state-actions">
          <button type="button" className="button button--primary" onClick={() => void ask()}>
            Install Shelfarr
          </button>
        </p>
      ) : null}
      <p role="status">{!standalone && outcome ? OUTCOMES[outcome] : ""}</p>
      {!standalone && !installed && !window.isSecureContext ? <p>This page isn't using a secure connection (HTTPS), so your browser may only add a shortcut that opens in the browser.</p> : null}
      {!standalone && !installed ? (
        <div className="read-install-guide">
          <div>
            <h3>Android</h3>
            <ol>
              <li>Open Shelfarr in Chrome.</li>
              <li>
                Tap <span aria-hidden="true">⋮</span> More, then <strong>Install and create shortcut</strong> or <strong>Add to Home screen</strong>.
              </li>
              <li>
                Tap <strong>Install</strong>.
              </li>
            </ol>
          </div>
          <div>
            <h3>iPhone and iPad</h3>
            <ol>
              <li>Open Shelfarr in Safari.</li>
              <li>
                Tap <strong>Share</strong>. On iPhone, you may need to tap <span aria-hidden="true">⋯</span> More first.
              </li>
              <li>
                Tap <strong>Add to Home Screen</strong>, keep <strong>Open as Web App</strong> on, then tap <strong>Add</strong>.
              </li>
            </ol>
          </div>
          <p>If Shelfarr asks you to sign in when you open it from your home screen, sign in there too.</p>
        </div>
      ) : null}
      <p>Shelfarr still needs a connection to this server. Without one, you can open only the books you downloaded on this device. Downloads continue only while Shelfarr is open, and your device may remove them when it needs space.</p>
    </section>
  );
}
