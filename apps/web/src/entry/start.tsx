import { flushSync } from "react-dom";
import { createRoot } from "react-dom/client";
import { EntryPage, entrySchema } from "./EntryPage";

type TypedField = { id: string; value: string };
type Selection = { start: number; end: number; direction: "forward" | "backward" | "none" };
type FocusedControl = { tag: string; id: string; name: string; value: string; text: string; selection: Selection | null };

function typedFields(container: HTMLElement): TypedField[] {
  return Array.from(container.querySelectorAll<HTMLInputElement>("input[id]:not([type=hidden])"))
    .filter((input) => input.value !== input.defaultValue)
    .map((input) => ({ id: input.id, value: input.value }));
}

function labelOf(element: Element) {
  return (element.textContent ?? "").replace(/\s+/gu, " ").trim();
}

function selectionOf(input: HTMLInputElement): Selection | null {
  try {
    if (input.selectionStart === null || input.selectionEnd === null) return null;
    return { start: input.selectionStart, end: input.selectionEnd, direction: input.selectionDirection ?? "none" };
  } catch {
    return null;
  }
}

function focusedControl(container: HTMLElement): FocusedControl | null {
  const active = container.ownerDocument.activeElement;
  if (!(active instanceof HTMLElement) || active === container || !container.contains(active)) return null;
  return {
    tag: active.tagName,
    id: active.id,
    name: active.getAttribute("name") ?? "",
    value: active.getAttribute("value") ?? "",
    text: labelOf(active),
    selection: active instanceof HTMLInputElement ? selectionOf(active) : null,
  };
}

function sameControl(element: Element, control: FocusedControl) {
  return element.tagName === control.tag && element.id === control.id && (element.getAttribute("name") ?? "") === control.name
    && (element.getAttribute("value") ?? "") === control.value && labelOf(element) === control.text;
}

function controlIn(container: HTMLElement, control: FocusedControl) {
  const candidates = control.id ? [container.ownerDocument.getElementById(control.id)] : Array.from(container.querySelectorAll(control.tag));
  const found = candidates.find((element) => element && container.contains(element) && sameControl(element, control));
  return found instanceof HTMLElement ? found : null;
}

function restoreFocus(container: HTMLElement, control: FocusedControl | null) {
  const element = control && controlIn(container, control);
  if (!control || !element) return;
  element.focus();
  if (!(element instanceof HTMLInputElement) || !control.selection) return;
  try {
    element.setSelectionRange(control.selection.start, control.selection.end, control.selection.direction);
  } catch {
    return;
  }
}

function restoreTypedValues(container: HTMLElement, typed: TypedField[]) {
  for (const field of typed) {
    const input = container.ownerDocument.getElementById(field.id);
    if (input instanceof HTMLInputElement && container.contains(input)) input.value = field.value;
  }
}

function showStartFailure(container: HTMLElement) {
  const message = container.ownerDocument.createElement("p");
  message.className = "form-error";
  message.setAttribute("role", "alert");
  message.textContent = "This page could not start. Reload to try again.";
  container.replaceChildren(message);
}

export function startEntry(container: HTMLElement, payload: string | null | undefined) {
  let data;
  try {
    data = entrySchema.parse(JSON.parse(payload ?? ""));
  } catch {
    if (!container.querySelector("form")) showStartFailure(container);
    return;
  }
  const typed = typedFields(container);
  const focused = focusedControl(container);
  const root = createRoot(container);
  flushSync(() => root.render(<EntryPage data={data} />));
  restoreTypedValues(container, typed);
  restoreFocus(container, focused);
}
