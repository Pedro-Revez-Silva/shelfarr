import { flushSync } from "react-dom";
import { createRoot } from "react-dom/client";
import { EntryPage, entrySchema } from "./EntryPage";

type TypedField = { id: string; value: string };
type Caret = { id: string; start: number | null; end: number | null };

function typedFields(container: HTMLElement): TypedField[] {
  return Array.from(container.querySelectorAll<HTMLInputElement>("input[id]:not([type=hidden])"))
    .filter((input) => input.value !== input.defaultValue)
    .map((input) => ({ id: input.id, value: input.value }));
}

function caretIn(container: HTMLElement): Caret | null {
  const active = container.ownerDocument.activeElement;
  if (!(active instanceof HTMLInputElement) || !active.id || !container.contains(active)) return null;
  try {
    return { id: active.id, start: active.selectionStart, end: active.selectionEnd };
  } catch {
    return { id: active.id, start: null, end: null };
  }
}

function inputIn(container: HTMLElement, id: string) {
  const input = container.ownerDocument.getElementById(id);
  return input instanceof HTMLInputElement && container.contains(input) ? input : null;
}

function carryOver(container: HTMLElement, typed: TypedField[], caret: Caret | null) {
  for (const field of typed) {
    const input = inputIn(container, field.id);
    if (input) input.value = field.value;
  }
  const input = caret && inputIn(container, caret.id);
  if (!caret || !input) return;
  input.focus();
  if (caret.start === null || caret.end === null) return;
  try {
    input.setSelectionRange(caret.start, caret.end);
  } catch {
    return;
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
  const caret = caretIn(container);
  const root = createRoot(container);
  flushSync(() => root.render(<EntryPage data={data} />));
  carryOver(container, typed, caret);
}
