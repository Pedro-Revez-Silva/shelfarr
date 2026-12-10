import { useEffect, useRef, type ComponentProps, type FormEvent, type ReactNode } from "react";
import { z } from "zod";
import { connectLink, parseConnectLink, parseSameOriginRoute, sameOriginRoute } from "./links";

const path = z.string().regex(/^\/(?!\/)[^\\\u0000-\u0020\u007f]*$/u).refine((route) => parseSameOriginRoute(route) !== null);
const post = z.object({ action: path, token: z.string().nullable() });
const messages = z.array(z.object({ kind: z.string(), message: z.string() }));
const common = z.object({
  version: z.literal(1), messages,
  home: path, account_name: z.string().nullable(), beta_label: z.string().nullable(),
});
const formPage = common.extend({ form: post });
const signIn = formPage.extend({
  page: z.literal("sign_in"),
  password_required: z.boolean(),
  provider: z.string(),
  sso: post.nullable(),
  local_fallback: z.boolean(),
  username: z.string(),
});
const verify = formPage.extend({ page: z.literal("verify"), back: path });
const signUp = formPage.extend({
  page: z.literal("sign_up"),
  name: z.string(),
  username: z.string(),
  errors: z.array(z.string()),
  invalid: z.array(z.string()),
});
const handoff = formPage.extend({ page: z.enum(["sso_sign_in", "sso_link"]), provider: z.string(), back: path });
const connect = formPage.extend({
  page: z.literal("connect"),
  connection: z.discriminatedUnion("state", [
    z.object({ state: z.literal("enter"), code: z.string(), unknown: z.boolean() }),
    z.object({ state: z.literal("decide"), code: z.string(), client: z.string(), requesting: z.boolean(), upgrade: z.boolean() }),
    z.object({ state: z.literal("other_account"), sign_out: post }),
  ]),
});
const connected = common.extend({ page: z.literal("connected"), heading: z.string(), detail: z.string(), account: path });
const connectUrl = z.string().regex(/^shelfarr:\/\/connect\?server=https%3A%2F%2F[A-Za-z0-9%._~-]+$/u).refine((link) => parseConnectLink(link) !== null);
const android = common.extend({
  page: z.literal("android"),
  channel: z.enum(["release", "development"]),
  availability: z.discriminatedUnion("state", [
    z.object({
      state: z.literal("unavailable"),
      regular: path.nullable(),
      diagnostics: z.discriminatedUnion("kind", [
        z.object({ kind: z.literal("misconfigured"), error: z.string() }),
        z.object({ kind: z.literal("channels") }),
      ]).nullable(),
    }),
    z.object({ state: z.literal("pending"), diagnostics: z.object({ last_problem: z.string().nullable() }).nullable() }),
    z.object({
      state: z.literal("ready"),
      version: z.string(),
      size: z.string(),
      min_sdk: z.number().int().nullable(),
      notes: z.string().nullable(),
      download: path,
      connect: z.object({ server: z.string(), url: connectUrl }).nullable(),
    }),
  ]),
});

export const entrySchema = z.discriminatedUnion("page", [signIn, verify, signUp, handoff, connect, connected, android]);

type Message = z.infer<typeof messages>[number];

const credentials = { autoCapitalize: "none", autoCorrect: "off", spellCheck: false } as const;

export function EntryPage({ data }: { data: z.infer<typeof entrySchema> }) {
  return (
    <>
      <a className="skip-link" href="#main">Skip to content</a>
      <div className="auth-shell">
        <header className="auth-header">
          <a className="wordmark" href={sameOriginRoute(data.home)} aria-label="Shelfarr">
            <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.6" aria-hidden="true" focusable="false"><path d="M4 4h5v16H4zM10 7h4v13h-4zM16 4l4-1 3 16-4 1z" /></svg>
            shelfarr
          </a>
          {data.beta_label ? <span className="preview-badge" title={data.beta_label} data-release-badge>Beta</span> : null}
          {data.account_name ? <span className="entry-account" data-entry-account>Signed in as <strong>{data.account_name}</strong></span> : null}
        </header>
        <main className={data.page === "android" ? "auth-main auth-main--wide" : "auth-main"} id="main"><EntryForm data={data} /></main>
      </div>
    </>
  );
}

function EntryForm({ data }: { data: z.infer<typeof entrySchema> }) {
  switch (data.page) {
    case "sign_in": return <SignIn data={data} />;
    case "verify": return <Verify data={data} />;
    case "sign_up": return <SignUp data={data} />;
    case "connect": return <Connect data={data} />;
    case "connected": return <ConnectionResult data={data} />;
    case "android": return <AndroidInstall data={data} />;
    default: return <SsoHandoff data={data} />;
  }
}

function Connect({ data }: { data: z.infer<typeof connect> }) {
  const { connection, account_name, form, messages } = data;
  if (connection.state === "other_account") {
    return (
      <Card heading="Different account" notices={messages}>
        <p className="lede">This code belongs to an app connected to a different Shelfarr account. Sign in with the account the app uses, then open the code again.</p>
        <form action={sameOriginRoute(connection.sign_out.action)} method="post" className="state-actions">
          <Token token={connection.sign_out.token} />
          <input type="hidden" name="_method" value="delete" />
          <button type="submit" className="button">Sign out</button>
        </form>
      </Card>
    );
  }
  if (connection.state === "enter") {
    return (
      <Card heading="Connect your Shelfarr app" notices={messages}>
        {connection.unknown ? <p className="form-error" role="alert">That code wasn't found, has expired or has already been used. Check it, or start again in the app.</p> : null}
        <p className="lede">Enter the code displayed in your Shelfarr app. Codes expire after ten minutes.</p>
        <form action={sameOriginRoute(form.action)} method="get" className="auth-form">
          <Field id="user_code" name="user_code" label="Connection code" defaultValue={connection.code} maxLength={32} autoComplete="off" autoCapitalize="characters" autoCorrect="off" spellCheck={false} autoFocus={!connection.code} enterKeyHint="go" className="code-input" />
          <button type="submit" className="button button--primary button--large">Check code</button>
        </form>
      </Card>
    );
  }

  const { client, code, requesting, upgrade } = connection;
  return (
    <Card heading={upgrade ? "Allow requesting from your app" : "Connect your Shelfarr app"} notices={messages}>
      <p className="lede">{upgrade
        ? <><strong>{client}</strong>, already connected as <strong>{account_name}</strong>, is asking to also request books.</>
        : <><strong>{client}</strong> is asking to connect as <strong>{account_name}</strong>.</>}</p>
      <p className="muted">Check that this code matches the one shown in the app you just opened:</p>
      <p className="user-code">{code.toUpperCase()}</p>
      {requesting ? (
        <div className="permissions">
          <p className="permissions-title">If you allow it, the app can:</p>
          <ul>
            <li>Browse and download your library, and save your reading and listening progress.</li>
            <li><strong>Search for titles and request ebooks and audiobooks as {account_name}.</strong> The server's usual request rules apply.</li>
            <li>See and cancel your own requests.</li>
          </ul>
          <p className="muted">It cannot see other people's requests, manage users or change server settings. You can revoke it from Account.</p>
          {upgrade ? <p className="muted">If you choose Not now, the app keeps its current read-and-listen access.</p> : null}
        </div>
      ) : <p className="muted">The app can browse and download your library and save your reading and listening progress. It cannot request books or manage your server. You can revoke it from Account.</p>}
      <p className="warning">Only approve a connection you started yourself. Do not approve a code someone sent you.</p>
      <form action={sameOriginRoute(form.action)} method="post" className="state-actions consent-actions">
        <Token token={form.token} />
        <input type="hidden" name="user_code" value={code} />
        <button type="submit" name="decision" value="allow" className="button button--primary button--large">{upgrade ? "Allow requesting" : requesting ? "Connect and allow requesting" : "Connect app"}</button>
        <button type="submit" name="decision" value="deny" className="button button--large">{upgrade ? "Not now" : "Deny"}</button>
      </form>
    </Card>
  );
}

function ConnectionResult({ data }: { data: z.infer<typeof connected> }) {
  return (
    <Card heading={data.heading} notices={data.messages}>
      <p className="lede">{data.detail}</p>
      <p className="muted">You can close this page, or <a href={sameOriginRoute(data.account)} className="entry-link">manage connected apps in Account</a>.</p>
    </Card>
  );
}

function Card({ heading, notices, children }: { heading: string; notices: Message[]; children: ReactNode }) {
  return (
    <section className="auth-card" aria-labelledby="entry-heading">
      <h1 id="entry-heading">{heading}</h1>
      {notices.map(({ kind, message }) => <p key={kind} className={kind === "alert" ? "form-error" : "notice"} role={kind === "alert" ? "alert" : "status"}>{message}</p>)}
      {children}
    </section>
  );
}

function Token({ token }: { token: string | null }) {
  return token ? <input type="hidden" name="authenticity_token" value={token} /> : null;
}

function Field({ label, id, children, ...input }: { label: string; id: string; children?: ReactNode } & ComponentProps<"input">) {
  return (
    <div className="field">
      <label htmlFor={id}>{label}</label>
      <input id={id} required {...input} />
      {children}
    </div>
  );
}

function SignIn({ data }: { data: z.infer<typeof signIn> }) {
  return (
    <Card heading="Sign in" notices={data.messages}>
      {data.local_fallback ? <p className="notice" role="status">This server normally signs you in with {data.provider}. This page is the local sign-in fallback.</p> : null}
      {!data.password_required ? <p className="warning">Passwords are switched off on this server. Enter your username to continue.</p> : null}
      {data.sso ? (
        <>
          <form action={sameOriginRoute(data.sso.action)} method="post" className="entry-sso-form" aria-label="Single sign-on">
            <Token token={data.sso.token} />
            <button type="submit" className="button button--primary button--large">Sign in with {data.provider}</button>
          </form>
          <p className="entry-divider"><span>or use your password</span></p>
        </>
      ) : null}
      <form action={sameOriginRoute(data.form.action)} method="post" className="auth-form" aria-label={data.password_required ? "Password sign-in" : "Username sign-in"}>
        <Token token={data.form.token} />
        <Field id="username" name="username" label="Username" autoComplete="username" autoFocus={data.local_fallback || !data.sso} defaultValue={data.username} enterKeyHint={data.password_required ? "next" : "go"} {...credentials} />
        {data.password_required ? <Field id="password" name="password" label="Password" type="password" autoComplete="current-password" maxLength={72} enterKeyHint="go" /> : null}
        <button type="submit" className={data.sso ? "button button--large" : "button button--primary button--large"}>
          {data.password_required ? "Sign in" : "Continue"}
        </button>
      </form>
    </Card>
  );
}

function Verify({ data }: { data: z.infer<typeof verify> }) {
  return (
    <Card heading="Two-step verification" notices={data.messages}>
      <p className="lede">Enter the code from your authenticator app.</p>
      <form action={sameOriginRoute(data.form.action)} method="post" className="auth-form">
        <Token token={data.form.token} />
        <Field id="otp_code" name="otp_code" label="Verification code" autoFocus maxLength={8} autoComplete="one-time-code" autoCapitalize="characters" autoCorrect="off" spellCheck={false} enterKeyHint="go" className="code-input" aria-describedby="otp-backup-hint">
          <p id="otp-backup-hint" className="muted">Lost your authenticator? Enter one of your backup codes instead.</p>
        </Field>
        <button type="submit" className="button button--primary button--large">Verify</button>
      </form>
      <p className="muted"><a href={sameOriginRoute(data.back)} className="entry-link">Cancel and sign in again</a></p>
    </Card>
  );
}

function SignUp({ data }: { data: z.infer<typeof signUp> }) {
  const summary = useRef<HTMLDivElement>(null);
  useEffect(() => { summary.current?.focus(); }, []);
  const invalid = (field: string) => data.invalid.includes(field) || undefined;
  return (
    <Card heading="Create your account" notices={data.messages}>
      <p className="lede">You are the first person on this server, so this account will be its administrator.</p>
      <form action={sameOriginRoute(data.form.action)} method="post" className="auth-form">
        <Token token={data.form.token} />
        {data.errors.length > 0 ? (
          <div className="form-error" role="alert" tabIndex={-1} ref={summary}>
            <p>The account could not be created.</p>
            <ul className="entry-error-list">{data.errors.map((error, index) => <li key={index}>{error}</li>)}</ul>
          </div>
        ) : null}
        <Field id="user_name" name="user[name]" label="Name" autoComplete="name" autoFocus={data.errors.length === 0} defaultValue={data.name} aria-invalid={invalid("name")} enterKeyHint="next" />
        <Field id="user_username" name="user[username]" label="Username" autoComplete="username" defaultValue={data.username} aria-invalid={invalid("username")} aria-describedby="sign-up-username-hint" enterKeyHint="next" {...credentials}>
          <p id="sign-up-username-hint" className="muted">Lowercase letters, numbers and underscores only.</p>
        </Field>
        <Field id="user_password" name="user[password]" label="Password" type="password" autoComplete="new-password" minLength={12} maxLength={72} aria-invalid={invalid("password")} aria-describedby="sign-up-password-hint" enterKeyHint="next">
          <p id="sign-up-password-hint" className="muted">At least 12 characters, with an uppercase letter, a lowercase letter and a number.</p>
        </Field>
        <Field id="user_password_confirmation" name="user[password_confirmation]" label="Confirm password" type="password" autoComplete="new-password" minLength={12} maxLength={72} aria-invalid={invalid("password_confirmation")} enterKeyHint="go" />
        <button type="submit" className="button button--primary button--large">Create account</button>
      </form>
    </Card>
  );
}

function SsoHandoff({ data }: { data: z.infer<typeof handoff> }) {
  const form = useRef<HTMLFormElement>(null);
  const submitting = useRef(false);
  useEffect(() => {
    const frame = requestAnimationFrame(() => { if (!submitting.current) form.current?.requestSubmit(); });
    const restore = (event: PageTransitionEvent) => { if (event.persisted) submitting.current = false; };
    window.addEventListener("pageshow", restore);
    return () => {
      cancelAnimationFrame(frame);
      window.removeEventListener("pageshow", restore);
    };
  }, []);
  const submit = (event: FormEvent<HTMLFormElement>) => {
    if (submitting.current) event.preventDefault();
    submitting.current = true;
  };
  const linking = data.page === "sso_link";
  return (
    <Card heading={`${linking ? "Opening" : "Redirecting to"} ${data.provider}`} notices={data.messages}>
      <p className="lede">{linking
        ? `Sign in to ${data.provider} to link it to your Shelfarr account. You come back to your account when ${data.provider} is done.`
        : `This server signs you in with ${data.provider}.`}</p>
      <div className="state-actions">
        <form ref={form} action={sameOriginRoute(data.form.action)} method="post" onSubmit={submit}>
          <Token token={data.form.token} />
          <button type="submit" className="button button--primary button--large">Continue to {data.provider}</button>
        </form>
      </div>
      <p className="muted">{linking
        ? <a href={sameOriginRoute(data.back)} className="entry-link">Cancel and go back to your account</a>
        : <>If {data.provider} is unavailable or you need local access, <a href={sameOriginRoute(data.back)} className="entry-link">use local sign-in instead</a>.</>}</p>
    </Card>
  );
}

function AndroidInstall({ data }: { data: z.infer<typeof android> }) {
  const development = data.channel === "development";
  return (
    <>
      <section className="auth-card" aria-labelledby="entry-heading">
        <h1 id="entry-heading" className="entry-title-row">
          Shelfarr for Android
          {development ? <span className="entry-tag">Development build</span> : null}
        </h1>
        <p className="lede">Read and listen to this server's library on your phone, including offline.</p>
        {development ? <p className="warning">Development builds change often and may be unstable. They install as a separate app next to the regular one (it is also called Shelfarr), with its own sign-in and downloads.</p> : null}
        <AndroidAvailability channel={data.channel} availability={data.availability} />
      </section>
      <section className="auth-card entry-aside" aria-labelledby="android-existing-heading">
        <h2 id="android-existing-heading">Already using Shelfarr on this phone?</h2>
        <p className="muted">You don't need this page: updates are offered inside the app, under Settings. Installing a newer build over the app keeps your account, downloads, progress and settings.</p>
        <p className="muted">Opening Shelfarr from here never replaces an existing connection; if the app is connected to another server it tells you how to switch.</p>
        <p className="muted">Don't uninstall the app to get past an installation error: uninstalling deletes its downloads and progress on the phone.</p>
      </section>
    </>
  );
}

function AndroidAvailability({ channel, availability }: Pick<z.infer<typeof android>, "channel" | "availability">) {
  if (availability.state === "unavailable") {
    const { regular, diagnostics } = availability;
    return (
      <>
        <p className="notice" role="status">This server doesn't offer the {channel} Android build.</p>
        {regular ? <p><a href={sameOriginRoute(regular)} className="entry-link">Get the regular Android app</a></p> : null}
        {diagnostics ? (
          <p className="muted" data-android-admin-note>
            {diagnostics.kind === "misconfigured"
              ? `${diagnostics.error}.`
              : <>Administrators choose the offered builds with <code>ANDROID_UPDATE_CHANNELS</code>.</>}
          </p>
        ) : null}
      </>
    );
  }
  if (availability.state === "pending") {
    const { diagnostics } = availability;
    return (
      <>
        <p className="notice" role="status">The app isn't ready on this server yet. The server downloads and checks it in the background; try again in a few minutes.</p>
        {diagnostics ? (
          <p className="muted" data-android-admin-note>
            {diagnostics.last_problem ? <>Last attempt: <code>{diagnostics.last_problem}</code>. </> : null}
            Run <code>bin/rails android_updates:refresh</code> on the server to try now, or <code>android_updates:status</code> for details.
          </p>
        ) : null}
      </>
    );
  }

  const { version, size, min_sdk, notes, download, connect } = availability;
  return (
    <>
      <dl className="entry-facts">
        <div><dt>Version</dt><dd>{version}</dd></div>
        <div><dt>Size</dt><dd>{size}</dd></div>
        {min_sdk !== null ? <div className="entry-facts__wide"><dt>Requires</dt><dd>Android API level {min_sdk} or newer</dd></div> : null}
      </dl>
      {notes ? (
        <details className="entry-details">
          <summary>What's new</summary>
          <div className="entry-notes">{notes}</div>
        </details>
      ) : null}
      <ol className="entry-steps">
        <li>
          <h2>1. Download and install</h2>
          <p className="muted">Android may ask you to keep the file and to allow installing apps from your browser (“Install unknown apps”). Allow it for this browser, open the downloaded file and tap <strong>Install</strong>.</p>
          <a href={sameOriginRoute(download)} id="android-download" className="button button--primary button--large">{`Download Shelfarr ${version}`}</a>
        </li>
        <li>
          <h2>2. Come back here and open Shelfarr</h2>
          {connect ? (
            <>
              <p className="muted">When Android says the app is installed, tap <strong>Done</strong>, return to this page and tap <strong>Open Shelfarr</strong>. The app opens with this server's address, <code>{connect.server}</code>, already filled in. Then sign in here in the browser as usual.</p>
              <a href={connectLink(connect.url)} id="android-open" className="button button--large">Open Shelfarr</a>
            </>
          ) : <p className="warning">This page isn't open over HTTPS, so it can't hand its address to the app. Open this page from your server's HTTPS address to finish setup, or type that address in the app.</p>}
          <p className="muted">A freshly installed app can't tell which server it was downloaded from, which is why this second step is needed once.</p>
        </li>
      </ol>
    </>
  );
}
