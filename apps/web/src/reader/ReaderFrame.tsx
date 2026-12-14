import { createContext, useContext, useMemo, useState, type MouseEvent, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { useServices } from "../services";
import { BackIcon } from "./icons";

export type BackTarget = { href: string; label: string; returns: boolean };

export function backTarget(referrer: string, id: string, mount: string, origin: string): BackTarget {
  const details = `${mount}/library/${id}`;
  let from: URL | null = null;
  try {
    from = referrer ? new URL(referrer) : null;
  } catch {
    from = null;
  }
  if (from && from.origin === origin && from.pathname === `${mount}/library`) return { href: `${mount}/library${from.search}`, label: "Back to the library", returns: true };
  return { href: details, label: "Back to the book", returns: from !== null && from.origin === origin && from.pathname === details };
}

async function goBack(event: MouseEvent<HTMLAnchorElement>, target: BackTarget, beforeLeave: (() => Promise<void>) | undefined) {
  if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
  event.preventDefault();
  await beforeLeave?.();
  if (target.returns && window.history.length > 1) window.history.back();
  else window.location.assign(target.href);
}

type ReaderLayout = "plain" | "listening" | "reading";

type Chrome = { tools: HTMLElement | null; status: (host: HTMLElement | null) => void };

const ReaderChrome = createContext<Chrome | null>(null);

export function ReaderTools({ children }: { children: ReactNode }) {
  const chrome = useContext(ReaderChrome);
  return chrome?.tools ? createPortal(children, chrome.tools) : null;
}

export function StatusHost({ className }: { className?: string }) {
  const chrome = useContext(ReaderChrome);
  return <div ref={chrome?.status} className={`reader-status-host${className ? ` ${className}` : ""}`} />;
}

type FrameProps = {
  id: string;
  title: string;
  author: string | null;
  kind?: string;
  children: ReactNode;
  footer?: ReactNode;
  tools?: ReactNode;
  back?: BackTarget;
  beforeLeave?: () => Promise<void>;
  layout?: ReaderLayout;
};

export function ReaderFrame({ id, title, author, kind, children, footer, tools, back, beforeLeave, layout = "plain" }: FrameProps) {
  const { boot } = useServices();
  const [target] = useState(() => back ?? backTarget(document.referrer, id, boot.mount, window.location.origin));
  const [toolsHost, setToolsHost] = useState<HTMLElement | null>(null);
  const [statusHost, setStatusHost] = useState<HTMLElement | null>(null);
  const chrome = useMemo<Chrome>(() => ({ tools: toolsHost, status: setStatusHost }), [toolsHost]);
  const compactBack = target.label.startsWith("Back ");
  const backWord = compactBack ? "Back" : target.label;
  const backRest = compactBack ? target.label.slice(4) : "";
  const titled = layout !== "listening";
  return (
    <ReaderChrome.Provider value={chrome}>
      <div className={`reader reader--${layout}`}>
        <header className="reader-bar">
          <a className="reader-back" href={target.href} onClick={(event) => void goBack(event, target, beforeLeave)}>
            <BackIcon />
            <span className="reader-back-word">{backWord}</span>
            {backRest ? <span className="reader-back-rest">{backRest}</span> : null}
          </a>
          <div className="reader-bar-title">
            {titled ? (
              <>
                <h1 id="reader-heading">{title}</h1>
                {author ? <p className="reader-author">{author}</p> : null}
              </>
            ) : (
              <>
                {kind ? <p className="reader-kind">{kind}</p> : null}
                <p className="reader-bar-book">{title}</p>
              </>
            )}
          </div>
          <div className="reader-bar-tools">
            <div className="reader-bar-slot" ref={setToolsHost} />
            {tools}
          </div>
        </header>
        <main id="main" className="reader-main" aria-labelledby="reader-heading">
          {children}
        </main>
        {footer && statusHost ? createPortal(footer, statusHost) : null}
        {footer && !statusHost ? <footer className="reader-footer">{footer}</footer> : null}
      </div>
    </ReaderChrome.Provider>
  );
}
