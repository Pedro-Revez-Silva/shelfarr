import { describe, expect, spyOn, test } from "bun:test";
import { cleanup, render, screen, waitFor } from "@testing-library/react";
import { EntryPage, entrySchema } from "../src/entry/EntryPage";
import { parseConnectLink, parseSameOriginRoute } from "../src/entry/links";

const form = { action: "/shelf/session", token: "test-form-token" };
const browser = (window as unknown as { happyDOM: { setURL(url: string): void } }).happyDOM;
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

  test("a route that the browser resolves away from this origin or into another host is refused", () => {
    for (const action of ["/.//other.example/post", "/%2e%2e//other.example/post", "/shelf/%zz", "/shelf/a?q=%", "/shelf/a#%4"]) {
      expect(entrySchema.safeParse({ ...frame, ...signIn, form: { ...form, action } }).success).toBe(false);
      expect(parseSameOriginRoute(action)).toBeNull();
    }
    for (const route of ["https://other.example/post", "//other.example/post", "javascript:alert(1)", "http://shelf.test:8080/post"]) {
      expect(parseSameOriginRoute(route)).toBeNull();
    }
  });

  test("a page without its own origin accepts no route, not even one in the same opaque origin", () => {
    const page = window.location.href;
    try {
      browser.setURL("about:blank");
      expect(window.location.origin).toBe("null");
      for (const route of ["/shelf/session", "javascript:alert(1)", "data:text/html,x", "about:blank"]) {
        expect(parseSameOriginRoute(route)).toBeNull();
      }
    } finally {
      browser.setURL(page);
    }
    expect(parseSameOriginRoute("/shelf/session")).toBe("/shelf/session");
  });

  test("routes keep their mount path, punctuation, existing escapes, query and fragment byte for byte", () => {
    const routes = ["", "/shelf", "/shelf+audio", "/b@ok:s;v=1,2$!'()*~"].flatMap((base) => [
      `${base}/`, `${base}/session/new?local=1`, `${base}/auth/oidc?oidc_sign_in=1`,
      `${base}/auth/oidc/link?oidc_link=Zm9vYmFyLWJhel9xdXV4LTAxMjM0NTY3ODlhYmNkZWZnaGlq`,
      `${base}/auth/oidc/link?oidc_link=a%2Fb%3D%3D&next=%2Fshelf%3Fx%3D1%26y%3D2`,
      `${base}/auth/oidc?oidc_sign_in=1&oidc_sign_in=2&scope=a&scope=b&flag&empty=&&tail=x=y`,
      `${base}/preview/account/security#single-sign-on`, `${base}/apps/android/release/33-abc.apk`, `${base}/caf%C3%A9%20books`,
      `${base}/connect?user_code=ABCD-EFGH`, `${base}/search?q=two+words%2Bplus&tag=a:b/c?d`, `${base}/%2fraw%2F%25%2541#a:b?c`,
    ]);
    expect(routes.map(parseSameOriginRoute)).toEqual(routes);
    expect(parseSameOriginRoute("/shelf/a|b^c[d]?q=`{x}|y")).toBe("/shelf/a%7Cb%5Ec%5Bd%5D?q=%60%7Bx%7D%7Cy");
    expect(parseSameOriginRoute("/shelf/./apps/../session")).toBe("/shelf/session");
    expect(parseSameOriginRoute("/shelf?")).toBe("/shelf");
  });

  test("every link and form target on each entry page is the payload's route", () => {
    const targets = () => [...document.querySelectorAll("a[href], form[action]")].map((element) => element.getAttribute(element.tagName === "A" ? "href" : "action"));
    const link = { ...form, action: "/shelf/auth/oidc/link?oidc_link=a%2Fb%3D%3D" };
    const pages = [
      [{ ...signIn, sso: { action: "/shelf/auth/oidc?oidc_sign_in=1", token: null } }, ["#main", "/shelf", "/shelf/auth/oidc?oidc_sign_in=1", "/shelf/session"]],
      [{ version: 1, page: "verify", messages: [], form, back: "/shelf/session/new" }, ["#main", "/shelf", "/shelf/session", "/shelf/session/new"]],
      [{ ...signIn, home: "/shelf+audio/", form: { ...form, action: "/shelf+audio/session" }, sso: { action: "/shelf+audio/auth/oidc?oidc_sign_in=1", token: null } }, ["#main", "/shelf+audio/", "/shelf+audio/auth/oidc?oidc_sign_in=1", "/shelf+audio/session"]],
      [{ version: 1, page: "sign_up", messages: [], form, name: "", username: "", errors: [], invalid: [] }, ["#main", "/shelf", "/shelf/session"]],
      [{ version: 1, page: "sso_sign_in", messages: [], form: link, provider: "Pocket ID", back: "/shelf/session/new?local=1" }, ["#main", "/shelf", link.action, "/shelf/session/new?local=1"]],
      [{ version: 1, page: "connect", messages: [], form: { ...form, action: "/shelf/connect" }, connection: { state: "enter", code: "", unknown: false } }, ["#main", "/shelf", "/shelf/connect"]],
      [{ version: 1, page: "connect", messages: [], form, connection: { state: "other_account", sign_out: { ...form, action: "/shelf/session" } } }, ["#main", "/shelf", "/shelf/session"]],
      [{ version: 1, page: "connected", messages: [], heading: "Connected", detail: "Done", account: "/shelf/profile#connected-apps" }, ["#main", "/shelf", "/shelf/profile#connected-apps"]],
    ] as const;
    const requestSubmit = spyOn(HTMLFormElement.prototype, "requestSubmit").mockImplementation(() => {});
    try {
      for (const [page, expected] of pages) {
        show(page);
        expect(targets()).toEqual([...expected]);
        cleanup();
      }
    } finally {
      requestSubmit.mockRestore();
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

  describe("Android installation page", () => {
    const ready = {
      state: "ready", version: "2026.11.33", size: "1.2 MB", min_sdk: 26, notes: "Faster sync\nNew player",
      download: "/shelf/apps/android/release/33-abc.apk",
      connect: { server: "https://books.example.org:8443/shelf", url: "shelfarr://connect?server=https%3A%2F%2Fbooks.example.org%3A8443%2Fshelf" },
    };
    const android = (availability: object, channel = "release") => ({ version: 1, page: "android", messages: [], channel, availability });

    test("a ready build offers the server's download, then the connect link for the installed app", () => {
      show(android(ready));

      expect(screen.getByRole("heading", { level: 1 }).textContent).toBe("Shelfarr for Android");
      expect(screen.getByRole("main").className).toBe("auth-main auth-main--wide");
      const download = screen.getByRole("link", { name: "Download Shelfarr 2026.11.33" });
      const open = screen.getByRole("link", { name: "Open Shelfarr" });
      expect([download.id, download.getAttribute("href")]).toEqual(["android-download", ready.download]);
      expect([open.id, open.getAttribute("href")]).toEqual(["android-open", ready.connect.url]);
      expect(download.compareDocumentPosition(open) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
      expect(screen.getByText(ready.connect.server).tagName).toBe("CODE");
      expect([...document.querySelectorAll(".entry-facts dd")].map((fact) => fact.textContent)).toEqual(["2026.11.33", "1.2 MB", "Android API level 26 or newer"]);
      expect(screen.getByText("What's new").closest("details")?.querySelector(".entry-notes")?.textContent).toBe("Faster sync\nNew player");
      expect(screen.getByRole("heading", { name: "Already using Shelfarr on this phone?" })).toBeTruthy();
      expect(screen.getByText(/Don't uninstall the app/)).toBeTruthy();
      expect(screen.queryByText("Development build")).toBeNull();
      expect(document.querySelector("[data-android-admin-note]")).toBeNull();
    });

    test("without an HTTPS address the page offers the download and explains why it cannot connect", () => {
      show(android({ ...ready, min_sdk: null, notes: null, connect: null }));

      expect(screen.getByRole("link", { name: "Download Shelfarr 2026.11.33" })).toBeTruthy();
      expect(screen.queryByRole("link", { name: "Open Shelfarr" })).toBeNull();
      expect(screen.getByText(/isn't open over HTTPS/)).toBeTruthy();
      expect(screen.queryByText(/Android API level/)).toBeNull();
      expect(screen.queryByText("What's new")).toBeNull();
    });

    test("a build that is still being fetched shows its diagnosis only in an administrator's payload", () => {
      show(android({ state: "pending", diagnostics: null }));
      expect(screen.getByRole("status").textContent).toMatch(/isn't ready on this server yet/);
      expect(screen.queryByRole("link", { name: /Download/ })).toBeNull();
      expect(document.querySelector("[data-android-admin-note]")).toBeNull();
      cleanup();

      show(android({ state: "pending", diagnostics: { last_problem: "catalog_network" } }));
      expect(document.querySelector("[data-android-admin-note]")?.textContent).toBe("Last attempt: catalog_network. Run bin/rails android_updates:refresh on the server to try now, or android_updates:status for details.");
      cleanup();

      show(android({ state: "pending", diagnostics: { last_problem: null } }));
      expect(document.querySelector("[data-android-admin-note]")?.textContent).toBe("Run bin/rails android_updates:refresh on the server to try now, or android_updates:status for details.");
    });

    test("a development channel the server does not offer links to the regular build", () => {
      show(android({ state: "unavailable", regular: "/shelf/apps/android", diagnostics: null }, "development"));

      expect(screen.getByRole("heading", { level: 1 }).textContent).toBe("Shelfarr for AndroidDevelopment build");
      expect(screen.getByText(/separate app next to the regular one/)).toBeTruthy();
      expect(screen.getByRole("status").textContent).toBe("This server doesn't offer the development Android build.");
      expect(screen.getByRole("link", { name: "Get the regular Android app" }).getAttribute("href")).toBe("/shelf/apps/android");
      expect(document.querySelector("[data-android-admin-note]")).toBeNull();
    });

    test("administrators see which setting decides the offered builds", () => {
      show(android({ state: "unavailable", regular: null, diagnostics: { kind: "misconfigured", error: "ANDROID_UPDATE_CHANNELS may only list release and development" } }));
      expect(document.querySelector("[data-android-admin-note]")?.textContent).toBe("ANDROID_UPDATE_CHANNELS may only list release and development.");
      expect(screen.queryByRole("link", { name: "Get the regular Android app" })).toBeNull();
      cleanup();

      show(android({ state: "unavailable", regular: null, diagnostics: { kind: "channels" } }));
      expect(document.querySelector("[data-android-admin-note]")?.textContent).toBe("Administrators choose the offered builds with ANDROID_UPDATE_CHANNELS.");
    });

    test("the payload can only link to this server's files and the Shelfarr connect address", () => {
      const accepts = (availability: object) => entrySchema.safeParse({ ...frame, ...android(availability) }).success;
      expect(accepts(ready)).toBe(true);
      for (const download of ["https://other.example/app.apk", "//other.example/app.apk", "javascript:alert(1)"]) {
        expect(accepts({ ...ready, download })).toBe(false);
      }
      for (const url of ["javascript:alert(1)", "https://other.example/", "shelfarr://connect?server=http%3A%2F%2Fbooks.example.org", "shelfarr://connect?server=https%3A%2F%2Fa&token=x", "intent://connect#Intent;end"]) {
        expect(accepts({ ...ready, connect: { ...ready.connect, url } })).toBe(false);
      }
      expect(accepts({ state: "unavailable", regular: "https://other.example/", diagnostics: null })).toBe(false);
      expect(accepts({ ...ready, download: "/.//other.example/app.apk" })).toBe(false);
      for (const url of ["shelfarr://connect?server=https%3A%2F%2F%25zz", "shelfarr://connect?server=https%3A%2F%2Freader%3Asecret%40books.example.org", "shelfarr://connect?server=https%3A%2F%2Freader%40books.example.org", "shelfarr://connect?server=https%3A%2F%2Fbooks.example.org%2F%3Fnext%3Dx", "shelfarr://connect?server=https%3A%2F%2Fbooks.example.org%23x"]) {
        expect([accepts({ ...ready, connect: { ...ready.connect, url } }), parseConnectLink(url)]).toEqual([false, null]);
      }
      for (const url of ["shelfarr://other?server=https%3A%2F%2Fa", "shelfarr://connect/x?server=https%3A%2F%2Fa", "shelfarr://connect?server=https%3A%2F%2Fa#x", "shelfarr://connect?server=https%3A%2F%2Fa&server=https%3A%2F%2Fb", "shelfarr://connect?other=https%3A%2F%2Fa"]) {
        expect(parseConnectLink(url)).toBeNull();
      }
      for (const url of [ready.connect.url, "shelfarr://connect?server=https%3A%2F%2F%5B2001%3Adb8%3A%3A1%5D%3A8443", "shelfarr://connect?server=https%3A%2F%2Fbooks.example.org"]) {
        expect(parseConnectLink(url)).toBe(url);
      }
      expect(entrySchema.safeParse({ ...frame, ...android(ready, "nightly") }).success).toBe(false);
    });
  });
});
