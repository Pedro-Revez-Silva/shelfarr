import { describe, expect, spyOn, test } from "bun:test";
import { render, screen, waitFor } from "@testing-library/react";
import { EntryPage, entrySchema } from "../src/entry/EntryPage";

const form = { action: "/shelf/session", token: "test-form-token" };
const frame = { home: "/shelf", account_name: null, beta_label: null };
const signIn = { version: 1, page: "sign_in", messages: [], form, password_required: true, username: "", provider: "Pocket ID", sso: null, local_fallback: false };

function show(data: object) {
  return render(<EntryPage data={entrySchema.parse({ ...frame, ...data })} />);
}

describe("TypeScript web entry", () => {
  test("sign-in uses native same-origin posts and compatible autofill fields", () => {
    const sso = { action: "/shelf/auth/oidc?oidc_sign_in=1", token: "test-sso-token" };
    show({ ...signIn, sso, username: "reader", messages: [{ kind: "alert", message: "Invalid username or password." }] });

    const passwordForm = screen.getByRole("form", { name: "Password sign-in" }) as HTMLFormElement;
    expect(passwordForm.getAttribute("action")).toBe(form.action);
    expect(passwordForm.method).toBe("post");
    expect(new FormData(passwordForm).get("authenticity_token")).toBe(form.token);
    expect(screen.getByLabelText("Username").getAttribute("autocomplete")).toBe("username");
    expect(screen.getByLabelText("Password").getAttribute("autocomplete")).toBe("current-password");
    expect(screen.getByLabelText("Password").getAttribute("type")).toBe("password");
    expect(screen.getByRole("alert").textContent).toBe("Invalid username or password.");

    const ssoForm = screen.getByRole("form", { name: "Single sign-on" }) as HTMLFormElement;
    expect(ssoForm.getAttribute("action")).toBe(sso.action);
    expect(new FormData(ssoForm).get("authenticity_token")).toBe(sso.token);
  });

  test("a server with passwords disabled offers username sign-in", () => {
    show({ ...signIn, password_required: false });
    expect(screen.queryByLabelText("Password")).toBeNull();
    expect(screen.getByRole("button", { name: "Continue" }).closest("form")?.getAttribute("action")).toBe(form.action);
  });

  test("two-step verification accepts authenticator and backup code input in one field", () => {
    show({ version: 1, page: "verify", messages: [], form: { ...form, action: "/shelf/session/submit_otp" }, back: "/shelf/session/new" });
    const input = screen.getByLabelText("Verification code");
    expect(input.getAttribute("autocomplete")).toBe("one-time-code");
    expect(input.getAttribute("maxlength")).toBe("8");
    expect(input.getAttribute("aria-describedby")).toBe("otp-backup-hint");
    expect(screen.getByRole("link", { name: "Cancel and sign in again" }).getAttribute("href")).toBe("/shelf/session/new");
  });

  test("registration focuses the server error and restores only the non-password fields", () => {
    show({ version: 1, page: "sign_up", messages: [], form, name: "Library Reader", username: "reader", errors: ["Password is too short"], invalid: ["password"] });
    expect(document.activeElement).toBe(screen.getByRole("alert"));
    expect((screen.getByLabelText("Name") as HTMLInputElement).value).toBe("Library Reader");
    const password = screen.getByLabelText("Password") as HTMLInputElement;
    expect(password.value).toBe("");
    expect(password.getAttribute("autocomplete")).toBe("new-password");
    expect(password.getAttribute("aria-invalid")).toBe("true");
    expect(screen.queryByLabelText("Role")).toBeNull();
  });

  test("the single sign-on handoff automatically posts its local form and offers a way back", async () => {
    const requestSubmit = spyOn(HTMLFormElement.prototype, "requestSubmit").mockImplementation(() => {});
    try {
      show({ version: 1, page: "sso_link", messages: [], form: { ...form, action: "/shelf/auth/oidc/link?oidc_link=test" }, provider: "Pocket ID", back: "/shelf/preview/account/security#single-sign-on" });
      await waitFor(() => expect(requestSubmit).toHaveBeenCalledTimes(1));
      expect(screen.getByRole("button", { name: "Continue to Pocket ID" }).closest("form")?.getAttribute("action")).toBe("/shelf/auth/oidc/link?oidc_link=test");
      expect(screen.getByRole("link", { name: "Cancel and go back to your account" }).getAttribute("href")).toBe("/shelf/preview/account/security#single-sign-on");
    } finally {
      requestSubmit.mockRestore();
    }
  });

  test("an entry payload cannot send a form or its hidden token to another origin", () => {
    for (const action of ["//other.example/post", "/\\other.example/post", "https://other.example/post", "/\n/other.example/post"]) {
      expect(entrySchema.safeParse({ ...frame, ...signIn, form: { ...form, action } }).success).toBe(false);
    }
  });

  test("app consent shows the account and requested access and posts an explicit decision", () => {
    show({
      version: 1, page: "connect", messages: [], account_name: "Reader",
      form: { ...form, action: "/shelf/connect" },
      connection: { state: "decide", code: "ABCD-EFGH", client: "Phone", requesting: true, upgrade: true },
    });
    expect(screen.getByText("ABCD-EFGH")).toBeTruthy();
    expect(screen.getByText(/request ebooks and audiobooks as Reader/)).toBeTruthy();
    const allow = screen.getByRole("button", { name: "Allow requesting" }) as HTMLButtonElement;
    const deny = screen.getByRole("button", { name: "Not now" }) as HTMLButtonElement;
    expect([allow.name, allow.value, deny.name, deny.value]).toEqual(["decision", "allow", "decision", "deny"]);
    expect(allow.form?.method).toBe("post");
    expect(allow.form?.getAttribute("action")).toBe("/shelf/connect");
    expect(allow.form ? new FormData(allow.form).get("user_code") : null).toBe("ABCD-EFGH");
  });

  test("another account can sign out without offering approval", () => {
    show({ version: 1, page: "connect", messages: [], form, connection: { state: "other_account", sign_out: form } });
    expect(screen.queryByRole("button", { name: /allow|connect app/i })).toBeNull();
    const signOut = screen.getByRole("button", { name: "Sign out" }) as HTMLButtonElement;
    expect(signOut.form ? new FormData(signOut.form).get("_method") : null).toBe("delete");
  });
});
