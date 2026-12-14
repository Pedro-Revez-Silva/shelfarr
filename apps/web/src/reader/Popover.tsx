import { useCallback, useEffect, useId, useLayoutEffect, useRef, useState, type ReactNode } from "react";

type Props = {
  label: string;
  trigger: ReactNode;
  children: ReactNode | ((close: () => void) => ReactNode);
  className?: string;
  triggerClassName?: string;
  panelClassName?: string;
  panelLabel?: string;
  align?: "start" | "end" | "center";
  placement?: "below" | "above";
  disabled?: boolean;
  title?: string;
  active?: boolean;
};

const FOCUSABLE = "input:not([disabled]), select:not([disabled]), button:not([disabled]), a[href], [tabindex]:not([tabindex='-1'])";

export function Popover({ label, trigger, children, className, triggerClassName, panelClassName, panelLabel, align = "end", placement = "below", disabled, title, active }: Props) {
  const panelId = useId();
  const [open, setOpen] = useState(false);
  const root = useRef<HTMLDivElement>(null);
  const button = useRef<HTMLButtonElement>(null);
  const panel = useRef<HTMLDivElement>(null);

  const close = useCallback((restore = true) => {
    setOpen(false);
    if (restore) button.current?.focus();
  }, []);

  useEffect(() => {
    if (!open) return;
    const outside = (event: PointerEvent) => {
      if (root.current && event.target instanceof Node && !root.current.contains(event.target)) close(false);
    };
    const escape = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      event.preventDefault();
      close();
    };
    document.addEventListener("pointerdown", outside);
    document.addEventListener("keydown", escape);
    panel.current?.querySelector<HTMLElement>(FOCUSABLE)?.focus();
    return () => {
      document.removeEventListener("pointerdown", outside);
      document.removeEventListener("keydown", escape);
    };
  }, [open, close]);

  useLayoutEffect(() => {
    const box = panel.current;
    if (!open || !box) return;
    const clamp = () => {
      box.style.removeProperty("--popover-shift");
      const rect = box.getBoundingClientRect();
      if (rect.width <= 0) return;
      const margin = 8;
      const viewport = document.documentElement.clientWidth || window.innerWidth;
      const maxLeft = Math.max(margin, viewport - margin - rect.width);
      const nextLeft = Math.min(Math.max(rect.left, margin), maxLeft);
      const shift = nextLeft - rect.left;
      if (Math.abs(shift) > 0.5) box.style.setProperty("--popover-shift", `${shift}px`);
    };
    clamp();
    window.addEventListener("resize", clamp);
    return () => {
      window.removeEventListener("resize", clamp);
      box.style.removeProperty("--popover-shift");
    };
  }, [open]);

  return (
    <div ref={root} className={`popover${className ? ` ${className}` : ""}`} data-open={open ? "true" : undefined}>
      <button
        ref={button}
        type="button"
        className={`reader-pill${active ? " reader-pill--active" : ""}${triggerClassName ? ` ${triggerClassName}` : ""}`}
        aria-label={label}
        aria-expanded={open}
        aria-controls={panelId}
        title={title ?? label}
        disabled={disabled}
        onClick={() => setOpen((shown) => !shown)}
      >
        {trigger}
      </button>
      <div ref={panel} id={panelId} role="dialog" aria-label={panelLabel ?? label} className={`popover-panel popover-panel--${align} popover-panel--${placement}${panelClassName ? ` ${panelClassName}` : ""}`} hidden={!open}>
        {typeof children === "function" ? children(() => close()) : children}
      </div>
    </div>
  );
}
