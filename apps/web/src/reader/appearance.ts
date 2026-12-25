import { DEFAULT_STYLE, FONT_SIZES, type EpubColors, type FontChoice, type SpacingChoice } from "./epub";

export const READING_THEMES = ["auto", "light", "sepia", "dark"] as const;
export type ReadingTheme = (typeof READING_THEMES)[number];
export const FONT_CHOICES: readonly FontChoice[] = ["publisher", "serif", "sans"];
export const SPACING_CHOICES: readonly SpacingChoice[] = ["compact", "comfortable", "relaxed"];

export type Appearance = { theme: ReadingTheme; fontSize: number; font: FontChoice; spacing: SpacingChoice };

export const APPEARANCE_KEY = "shelfarr.reader.appearance";
const DEFAULT_APPEARANCE: Appearance = { theme: "auto", fontSize: DEFAULT_STYLE.fontSize, font: DEFAULT_STYLE.font, spacing: DEFAULT_STYLE.spacing };

const FIXED: Record<Exclude<ReadingTheme, "auto">, Required<EpubColors>> = {
  light: { ink: "#211c16", surface: "#fffdf9", highlight: "#f6e3d8" },
  sepia: { ink: "#3b2e20", surface: "#f4ead5", highlight: "#e6cfa7" },
  dark: { ink: "#ece3d4", surface: "#1b1713", highlight: "#4a2e21" },
};

function oneOf<T extends string>(choices: readonly T[], value: unknown, fallback: T): T {
  return choices.find((choice) => choice === value) ?? fallback;
}

export function readAppearance(storage: Storage | null): Appearance {
  let raw: unknown = null;
  try {
    raw = JSON.parse(storage?.getItem(APPEARANCE_KEY) ?? "null");
  } catch {
    raw = null;
  }
  if (!raw || typeof raw !== "object") return DEFAULT_APPEARANCE;
  const value = raw as Record<string, unknown>;
  const size = typeof value["fontSize"] === "number" ? Math.round(value["fontSize"]) : DEFAULT_APPEARANCE.fontSize;
  return {
    theme: oneOf(READING_THEMES, value["theme"], DEFAULT_APPEARANCE.theme),
    fontSize: Math.max(FONT_SIZES.min, Math.min(FONT_SIZES.max, size)),
    font: oneOf(FONT_CHOICES, value["font"], DEFAULT_APPEARANCE.font),
    spacing: oneOf(SPACING_CHOICES, value["spacing"], DEFAULT_APPEARANCE.spacing),
  };
}

export function writeAppearance(storage: Storage | null, appearance: Appearance): void {
  try {
    storage?.setItem(APPEARANCE_KEY, JSON.stringify(appearance));
  } catch {
    return;
  }
}

export function themeColors(theme: ReadingTheme, narrated: boolean, element: Element = document.body): EpubColors {
  const chosen = theme === "auto" ? appColors(element) : FIXED[theme];
  return narrated ? chosen : { ink: chosen.ink, surface: chosen.surface };
}

function appColors(element: Element): Required<EpubColors> {
  const style = getComputedStyle(element);
  return { ink: style.getPropertyValue("--ink").trim(), surface: style.getPropertyValue("--surface").trim(), highlight: style.getPropertyValue("--accent-soft").trim() };
}

export function storage(): Storage | null {
  try {
    return window.localStorage;
  } catch {
    return null;
  }
}
