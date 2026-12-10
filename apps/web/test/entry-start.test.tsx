import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { startEntry } from "../src/entry/start";

const payload = JSON.stringify({
  version: 1, page: "sign_in", messages: [], home: "/shelf", account_name: null, beta_label: null,
  form: { action: "/shelf/session", token: "test-form-token" }, password_required: true, username: "", provider: "Pocket ID", sso: null, local_fallback: false,
});
const serverForm = `
  <main id="main"><h1>Sign in</h1>
    <form action="/shelf/session" method="post" class="auth-form" aria-label="Password sign-in">
      <input type="hidden" name="authenticity_token" value="test-form-token">
      <label for="username">Username</label><input id="username" name="username" value="" required>
      <label for="password">Password</label><input id="password" name="password" type="password" required>
      <button type="submit">Sign in</button>
    </form>
  </main>`;

function serverRenderedEntry(markup: string) {
  const container = document.createElement("div");
  container.id = "shelfarr-entry";
  container.innerHTML = markup;
  document.body.append(container);
  return container;
}

function field(container: HTMLElement, id: string) {
  return container.querySelector<HTMLInputElement>(`#${id}`)!;
}

afterEach(() => {
  document.body.replaceChildren();
});

describe("starting the entry over its server-rendered form", () => {
  test("keeps what the reader typed, the focused field and its caret when the script takes over", () => {
    const container = serverRenderedEntry(serverForm);
    const original = field(container, "password");
    field(container, "username").value = "reader";
    original.value = "typed-before-the-script";
    original.focus();
    original.setSelectionRange(4, 8, "backward");

    act(() => startEntry(container, payload));

    const password = field(container, "password");
    expect(password).not.toBe(original);
    expect(Object.keys(container).some((key) => key.startsWith("__reactContainer"))).toBe(true);
    expect(field(container, "username").value).toBe("reader");
    expect(password.value).toBe("typed-before-the-script");
    expect(document.activeElement).toBe(password);
    expect([password.selectionStart, password.selectionEnd, password.selectionDirection]).toEqual([4, 8, "backward"]);
    expect(container.querySelectorAll("form").length).toBe(1);
  });

  test("keeps keyboard focus on the approval button the reader tabbed to", () => {
    const consent = JSON.stringify({
      version: 1, page: "connect", messages: [], home: "/shelf", account_name: "Reader", beta_label: null,
      form: { action: "/shelf/connect", token: "test-form-token" }, connection: { state: "decide", code: "abcd-efgh", client: "Shelfarr for Android", requesting: true, upgrade: true },
    });
    const container = serverRenderedEntry(`
      <form action="/shelf/connect" method="post" class="state-actions consent-actions">
        <input type="hidden" name="authenticity_token" value="test-form-token">
        <input type="hidden" name="user_code" value="abcd-efgh">
        <button type="submit" name="decision" value="allow">Allow requesting</button>
        <button type="submit" name="decision" value="deny">Not now</button>
      </form>`);
    container.querySelector<HTMLButtonElement>("button[value=deny]")!.focus();

    act(() => startEntry(container, consent));

    const focused = document.activeElement as HTMLButtonElement;
    expect(Object.keys(container).some((key) => key.startsWith("__reactContainer"))).toBe(true);
    expect([focused.tagName, focused.name, focused.value, focused.textContent]).toEqual(["BUTTON", "decision", "deny", "Not now"]);
  });

  test("keeps keyboard focus on the home link even though the server indents its label", () => {
    const container = serverRenderedEntry(`
      <header class="auth-header">
        <a class="wordmark" href="/shelf" aria-label="Shelfarr">
          <svg width="26" height="26" aria-hidden="true"></svg>
          shelfarr
        </a>
      </header>${serverForm}`);
    container.querySelector<HTMLAnchorElement>("a.wordmark")!.focus();

    act(() => startEntry(container, payload));

    const focused = document.activeElement as HTMLAnchorElement;
    expect(Object.keys(container).some((key) => key.startsWith("__reactContainer"))).toBe(true);
    expect([focused.tagName, focused.getAttribute("href"), focused.textContent?.trim()]).toEqual(["A", "/shelf", "shelfarr"]);
  });

  test("leaves the usable server form and its typed values in place when the payload cannot be read", () => {
    const container = serverRenderedEntry(serverForm);
    const username = field(container, "username");
    username.value = "reader";

    startEntry(container, "{not json");

    expect(field(container, "username")).toBe(username);
    expect(username.value).toBe("reader");
    expect(container.querySelector("[role=alert]")).toBeNull();
  });

  test("explains the failure when a page without a server form cannot start", () => {
    const container = serverRenderedEntry(`<p class="boot-message">Opening Shelfarr…</p>`);

    startEntry(container, JSON.stringify({ version: 2 }));

    expect(container.querySelector("[role=alert]")?.textContent).toBe("This page could not start. Reload to try again.");
  });
});
