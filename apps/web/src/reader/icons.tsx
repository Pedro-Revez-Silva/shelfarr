import type { ReactNode } from "react";

function Icon({ children, size = 20, className }: { children: ReactNode; size?: number; className?: string }) {
  return (
    <svg className={className ? `icon ${className}` : "icon"} width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={1.8} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" focusable="false">
      {children}
    </svg>
  );
}

export function BackIcon() {
  return (
    <Icon size={18}>
      <path d="M15 5l-7 7 7 7" />
    </Icon>
  );
}

export function PlayIcon({ size = 30 }: { size?: number }) {
  return (
    <Icon size={size}>
      <path d="M8 5.5v13a1 1 0 0 0 1.5.86l10.4-6.5a1 1 0 0 0 0-1.72L9.5 4.64A1 1 0 0 0 8 5.5z" fill="currentColor" stroke="none" />
    </Icon>
  );
}

export function PauseIcon({ size = 30 }: { size?: number }) {
  return (
    <Icon size={size}>
      <rect x="6.5" y="5" width="4" height="14" rx="1.2" fill="currentColor" stroke="none" />
      <rect x="13.5" y="5" width="4" height="14" rx="1.2" fill="currentColor" stroke="none" />
    </Icon>
  );
}

export function SkipIcon({ direction, seconds }: { direction: "back" | "forward"; seconds: number }) {
  const arrow = direction === "back" ? "M4.5 4.5v4.8h4.8" : "M19.5 4.5v4.8h-4.8";
  const arc = direction === "back" ? "M4.9 9.3A8 8 0 1 1 4 13.5" : "M19.1 9.3A8 8 0 1 0 20 13.5";
  return (
    <svg className="icon icon--skip" width={30} height={30} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={1.7} strokeLinecap="round" strokeLinejoin="round" aria-hidden="true" focusable="false">
      <path d={arc} />
      <path d={arrow} />
      <text x="12" y="15.6" textAnchor="middle" fontSize="7.4" fontWeight="650" fill="currentColor" stroke="none" fontFamily="system-ui, sans-serif">
        {seconds}
      </text>
    </svg>
  );
}

export function PreviousIcon() {
  return (
    <Icon size={24}>
      <path d="M6 5v14" />
      <path d="M18 5.8v12.4a.8.8 0 0 1-1.24.67L8.6 12.67a.8.8 0 0 1 0-1.34l8.16-6.2A.8.8 0 0 1 18 5.8z" fill="currentColor" stroke="none" />
    </Icon>
  );
}

export function NextIcon() {
  return (
    <Icon size={24}>
      <path d="M18 5v14" />
      <path d="M6 5.8v12.4a.8.8 0 0 0 1.24.67l8.16-6.2a.8.8 0 0 0 0-1.34L7.24 5.13A.8.8 0 0 0 6 5.8z" fill="currentColor" stroke="none" />
    </Icon>
  );
}

export function ListIcon() {
  return (
    <Icon>
      <path d="M9 6h11M9 12h11M9 18h11" />
      <circle cx="4.5" cy="6" r="1" fill="currentColor" stroke="none" />
      <circle cx="4.5" cy="12" r="1" fill="currentColor" stroke="none" />
      <circle cx="4.5" cy="18" r="1" fill="currentColor" stroke="none" />
    </Icon>
  );
}

export function MoonIcon() {
  return (
    <Icon>
      <path d="M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z" />
    </Icon>
  );
}

export function GaugeIcon() {
  return (
    <Icon>
      <path d="M4.2 17a8.5 8.5 0 1 1 15.6 0" />
      <path d="M12 13l4-4.5" />
      <circle cx="12" cy="13" r="1.3" fill="currentColor" stroke="none" />
    </Icon>
  );
}

export function VolumeIcon({ muted }: { muted: boolean }) {
  return (
    <Icon>
      <path d="M4 9.5h3.5L12 5.5v13l-4.5-4H4z" fill="currentColor" fillOpacity={0.12} />
      {muted ? (
        <path d="M16 9.5l5 5M21 9.5l-5 5" />
      ) : (
        <>
          <path d="M15.5 9a4 4 0 0 1 0 6" />
          <path d="M18 6.5a7.5 7.5 0 0 1 0 11" />
        </>
      )}
    </Icon>
  );
}

export function ClockIcon() {
  return (
    <Icon>
      <circle cx="12" cy="12" r="8.5" />
      <path d="M12 7.5V12l3 2" />
    </Icon>
  );
}

export function DownloadIcon() {
  return (
    <Icon size={18}>
      <path d="M12 4v11" />
      <path d="M7.5 10.5L12 15l4.5-4.5" />
      <path d="M5 19.5h14" />
    </Icon>
  );
}

export function CheckIcon({ size = 18 }: { size?: number }) {
  return (
    <Icon size={size}>
      <path d="M5 12.5l4.5 4.5L19 7.5" />
    </Icon>
  );
}

export function FullscreenIcon({ active }: { active: boolean }) {
  return (
    <Icon>
      {active ? <path d="M9 4v5H4M15 4v5h5M9 20v-5H4M15 20v-5h5" /> : <path d="M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5" />}
    </Icon>
  );
}

export function CloseIcon() {
  return (
    <Icon>
      <path d="M6 6l12 12M18 6L6 18" />
    </Icon>
  );
}

export function ChevronIcon({ direction }: { direction: "left" | "right" }) {
  return <Icon size={22}>{direction === "left" ? <path d="M15 5l-7 7 7 7" /> : <path d="M9 5l7 7-7 7" />}</Icon>;
}

export function BookmarkIcon() {
  return (
    <Icon size={16}>
      <path d="M7 4.5h10v15l-5-3.5-5 3.5z" />
    </Icon>
  );
}
