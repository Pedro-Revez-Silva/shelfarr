# TypeScript web experience

The TypeScript app runs on the existing Rails server. It covers Library and the online reader,
Find and requests, Account, and the administrator's Server pages. Rails continues to handle
authentication, account permissions, media files, settings and background jobs.

For enabled accounts, signing in normally lands in Library. Everyday web bookmarks for search,
requests, uploads, profile and administrator settings open the corresponding TypeScript screen.
The Server sections group settings by task, with one save per settings card. On narrow screens
all section links remain visible without a sideways swipe.

The sign-in, first-run registration, two-step verification, single sign-on handoff and app consent pages
mount the TypeScript entry bundle. Rails sends an escaped, private startup document with the
page variant, status messages, and same-origin action paths and CSRF tokens. The browser
submits ordinary POST forms to the existing session, registration, single sign-on and app
consent endpoints.
These routes previously rendered the forms in ERB. Their action and field names, redirects and
validation stay the same. The older form remains available when the rollout or bundle is absent.

The public Android installation page at `/apps/android` mounts the same bundle. Its startup
document carries the channel, the build's version, size, minimum Android level, notes, the
same-origin APK path and the `shelfarr://connect` address. Build diagnostics are included only
for administrators. The APK, feed and in-app update routes are unchanged.

The TypeScript reader and Downloads use Shelfarr's existing browser download storage, including
EPUBs, PDFs, comics, audiobooks and read-along. The installed web app keeps its launch address.
The native APIs and experimental Go server keep their existing contracts.

## Enabling it

Production Rails enables the TypeScript app for every account by default. To enable it in a
development installation, set `SHELFARR_WEB_PREVIEW_USER_IDS=all`. A comma-separated list of
up to 100 positive user IDs supports a limited rollout. The experimental Go server continues
to use its numeric allowlist.

Set `SHELFARR_WEB_PREVIEW_USER_IDS` to an empty string to restore the classic pages.
An unset value outside production Rails or a malformed entry also disables the TypeScript app.
Changing this setting keeps saved places, reading statuses and downloads.

An enabled user can open `<your server>/preview` directly or enter through the normal home
address. Redirects require the TypeScript bundle and an enabled session. Existing partial page
requests and notices from Rails forms continue to use their existing views.

Enforcement is server-side, in one concern (`WebPreviewAccess`), on the shell and on every JSON
action:

| Situation | Shell (HTML) | JSON |
| --- | --- | --- |
| feature off (no valid list) | 404, even signed out | 404 `{"error":"not_found"}` |
| signed out | redirect to sign-in, returning to the preview | 401 `{"error":"signed_out"}` |
| signed in, not on the list | 404 | 404 `{"error":"not_found"}` |
| on the list | shell | JSON |

## Where it lives

| Purpose | Path (under the deployment subpath, if any) |
| --- | --- |
| shell | `/preview` (redirects), `/preview/library`, `/preview/library/:id` |
| JSON | `/preview/api/v1/...` |
| static assets | `/assets/web/preview-<digest>.js` and `.css` |

The Library, Find, Requests, Account and Server shell runs under `/preview`. The reader and
Downloads use `/read`, which stays the installed app's start URL. Library scroll positions live
in the browser's history entry.
`RAILS_RELATIVE_URL_ROOT` is supported: the server builds the mount, API base and every
handoff link, and the browser tests run the full flow under `/shelf`.

## Authentication, CSRF and account binding

The browser keeps using the Rails cookie session. No bearer token is minted into JavaScript and
`/api/consumer/v1` (native, Kobo, consumer apps) is untouched.

- Mutations (`PUT`) need Rails' `X-CSRF-Token` (from the shell's `csrf-meta-tags`).
- **Every** request, reads included, must send `X-Shelfarr-Account: <id of the account the page
  was built for>`. A missing or different value is `401 {"error":"account_changed"}` before any
  data is read or written. A custom request header also makes a cross-site page need a CORS
  preflight.
- Every success body repeats `account`. The client refuses a body for another account and
  locks the tab.
- A locked tab (signed out, or account changed in another tab) cancels in-flight queries,
  empties the query cache and renders only an explanation with a way back; it never renders
  data from before.
- The page keeps one trust state: `trusted`, `checking` or `unverified`. Every window `focus`,
  `pageshow` or visible-document event starts a new generation and a fresh `GET session` (events
  in the same burst share one request); only the check of the latest generation can change the
  state, so an older answer can never confirm a newer event. While `checking`, every personal
  response is held. It is delivered only once the check confirms the same account. A failed or
  timed-out (8 s) check leaves the page `unverified`: held and later responses are refused with a
  retryable error that triggers a new check, so recovery is always a fresh positive answer.
  Authoritative `signed_out` / `account_changed` answers are processed immediately, never
  queued behind a check, and held requests honour cancellation.
- Query keys start with `["account", <id>]`. The checks above run without any user action, so a
  switch in another tab is noticed on return.
  A response the server generated for the old account before the first check started cannot be
  told apart from a normal one; it was the old account's data at request time.

## Contract (v1)

Before this change there was no session-authenticated catalogue read for the browser (the
consumer API is bearer-only) and only one account-race-prone status write. Now (all `private,
no-store`, JSON, errors `{"error": code, "message"?: text}`):

| Request | Success body | Notes |
| --- | --- | --- |
| `GET session` | `{account:{id,name}, server:{name,version}, links:{legacy_library,discover,requests,account}, admin?:{url}}` | `admin` exists only for admins. Links are server-built paths. |
| `GET library?q&type&status&sort&cursor&limit` | `{account, items:[summary], next_cursor}` | `Consumer::Catalog` with the web reader formats; the same cursors as `/read`. 400 `invalid_request` for bad filters. |
| `GET continue?type` | `{account, items:[summary]}` | `Consumer::ContinueReading`, up to 3. |
| `GET library/:id` | `{account, publication:{summary + description, files[]}}` | 404 `not_found` for unknown, unacquired or deleted books. Writes nothing. |
| `PUT library/:id/reading_status` `{status}` | as `GET library/:id` | `Consumer::ReadingStatus.set`; keeps the saved place. 422 `invalid_reading_status` / `invalid_csrf`. |

`summary` is `{id, title, author|null, book_type, content_kind, format_label, availability,
action, cover:{url|null, style}, reading_status, progress|null, progress_label, reader_url}`.
`progress` is `{asset_id, position_seconds|null, fraction|null, page|null, version,
observed_at|null, updated_at}`: exact asset identity, the device activity time and the server
receipt time are passed through unchanged. `description` is plain text (markup stripped by the
server, and rendered as text, never HTML, by the client). `cover.url` is a plain `https` address
(no credentials) fetched by the browser directly, exactly as in the classic UI; the generated
cover is the fallback for a missing or failing image. `reader_url` retains the `/read/:id`
fallback address, including the deployment subpath. The TypeScript app uses the boot's
`reader_formats` to open supported files in its own reader.

The reader and progress endpoints below share the existing conflict and `observed_at` rules.

Library administration adds to this contract without changing existing fields:

| Request | Success body | Notes |
| --- | --- | --- |
| `GET library?source=audible` | as `GET library` | Books explicitly linked to an active, purchased Audible audiobook. Other `source` values return 400 `invalid_request`. The Server Audible catalogue also shows identifier matches and titles awaiting backup. In the all-accounts rollout, old Library bookmarks preserve their filters and open the first page. |
| `GET library/:id` | adds `download_url` | `/preview/library_files/:id/download`, the classic download behaviour under the preview's access rules. A failure redirects to `/preview/library/:id?download=failed`, which explains it on the details page. The page offers Download even when the reader cannot open the format. |
| `GET library/:id` (administrators) | `management` adds `removal:{revision}` | `revision` is a SHA-256 of the book id, its path, its exact request ids and its last update time. |
| `POST library/:id/removal` `{revision}` | `{account, removal:{files:"kept", message}}` | Administrators only (404 otherwise). Record-only removal through `Book#remove_from_library_as_admin!`: the book, its requests and their uploads (including any upload input not yet imported) are removed, and library files are never touched. The administrator role and the session are checked again inside both locked removal transactions (404 `not_found` or 401 `signed_out`). 409 `book_changed` when the revision no longer matches under either removal lock, 409 `removal_blocked` with the domain's reason, 400 `invalid_request` without a revision. |

The shapes are defined once, in `apps/web/src/contract.ts` (zod schemas, types inferred). The
client validates every response and boot payload against them instead of casting.

### Temporary ownership and the Go-compatible target

Rails owns these endpoints for now (`app/controllers/web_preview/*`), reusing the domain
services (`Consumer::Catalog`, `Consumer::Publication`, `Consumer::ContinueReading`,
`Consumer::ReadingStatus`). A Go replacement must keep the same paths, JSON shapes, error codes,
`private, no-store`, account-header rule and the cookie-session plus CSRF contract (or an explicit,
tested session handover that preserves account and offline-outbox ownership). Routes for the
SPA itself can move to `/` or `/read` only with the transition described in
`backend-migration.md` (worker scope, app id and start URL, outbox keys).

## Build and delivery

- Source: `apps/web` (Bun, `bun.lock` pinned, exact dependency versions).
- `cd apps/web && bun install --frozen-lockfile && bun run verify` runs the strict typecheck,
  the component and contract tests and the build.
- The build writes `app/assets/builds/web/preview.{js,css}` (git-ignored). Propshaft digests
  them at `assets:precompile`, which also rewrites the font URLs; the shell uses the normal
  asset helpers, so the files are served like every other asset: `Cache-Control: public,
  max-age=31556952`, gzip by Thruster, unversioned names are 404.
- The production `Dockerfile` has a `web-build` stage on a pinned `oven/bun` image that runs
  the typecheck and build and copies the output in before `assets:precompile`. The final image
  contains no JavaScript runtime and serving needs none.
- CI: a `web-preview` job (typecheck, tests, `bun audit`, build) and a Bun build step before the
  Rails quality gate, whose shell tests need the built files. The Rails test helper builds them
  if they are missing.
- Single bundle, no code splitting: Propshaft digests file names but does not rewrite chunk
  imports.
- The shell sends a strict CSP: scripts, styles and fonts from this server only, no inline
  script or style, `https:` images for remote covers. zod runs in `jitless` mode because its
  default fast path uses `eval`, which that policy forbids. The browser tests fail on any
  `securitypolicyviolation`.

## Behaviour worth knowing

- **Back** restores the filters (they are in the URL), the loaded pages and the scroll position.
  Within the app the query cache makes this immediate; after leaving the app (the reader) and
  coming back, up to 20 pages are replayed from the history entry and the scroll position is
  restored.
- Opening details never writes. Only the reading-status control does.
- A deleted book, a book whose files vanished, a broken cover, a lost session, a network
  failure and an account switch each have a distinct, recoverable state.
- Network mode is `always`: a request is attempted even if the browser believes it is offline
  and failures are reported, instead of waiting silently.

## Verification

- `bun test`: contract, client, account-guard, library, details and restoration behaviour.
- Rails: access/flag, CSRF, account binding, catalogue/continue/details/status contracts, plain
  text sanitising, subpath.
- Real Chromium (`test/system/web_release_journey_test.rb`): Library as the entry point, local
  matches in Find, online file selection, and Server navigation at desktop and phone widths.

## Go-served reader (later slice)

When the experimental Go runtime serves these screens, Details and "Keep going" link EPUBs and audiobooks to an online
reader and player at `/preview/library/:id/read` instead of the Rails `/read/:id` (the JSON `reader_url` keeps its Rails
meaning; the Go link is derived in the client). PDFs and comics open there too when the asset build carries the page
engine, and stay honestly unavailable otherwise. See
[`go-http-migration.md`](go-http-migration.md#online-epub-reader-and-audiobook-player-opt-in).

With the Go runtime's `-web-offline` option an EPUB can also be saved in the browser and read from Downloads while the
server is unreachable, through a worker scoped to `/preview/library/` and kept apart from the Rails `/read` worker and
its storage; see [`go-http-migration.md`](go-http-migration.md#offline-epub-reading-opt-in).

## Earlier Rails preview reader and Downloads

Under Rails the preview now opens its own reader and player instead of handing off to `/read/:id`, using the same
TypeScript reader, page reader and offline code as the Go runtime. Rails answers the Go browser contract through a small
session adapter, so the client code is shared rather than forked:

| Route | Answer |
| --- | --- |
| `GET /preview/read/:id`, `GET /preview/read/downloads` | A static shell, identical for every visitor (no account, no CSRF meta), with the Go boot shape and `runtime: "rails"`. Reader policy as in Go; Downloads uses the Library policy. Access rules as the other preview shells (404 off/not listed, sign-in redirect). |
| `GET /preview/library/:id/read`, `GET /preview/library/downloads` | After the same access rules, `302` to `/preview/read/:id` and `/preview/read/downloads` under the deployment path. These interim addresses lie inside the experimental Go runtime's worker scope, so Rails serves nothing else there. |
| `GET /preview/api/v1/auth/bootstrap` | Signed in: `{authenticated:true, account, csrf_token, expires_in:7200, offline_expires_in}`. The token is Rails' own form token; `offline_expires_in` is the session's remaining life: the earlier of `created_at` + `session_max_age_days` and the expiry signed into the `session_id` cookie, capped at 30 days; `offline_continuity` is this browser's offline marker (below) exactly as the request carried it, and is absent when it carried none; a signed-in bootstrap never sets the marker (signed-out and 404 answers replace it, below). Signed out: `{authenticated:false, csrf_token, expires_in, sign_in:{available:false, reason:"rails_sign_in"}}`; the page then links to Rails' sign-in, which returns to it. 404 when the preview is off or the account is not listed. |
| `GET /preview/api/v1/library/:id/reader` | The Go reader publication. Every browser format (EPUB, PDF, CBZ, audio) is listed with an account-bound media URL; `other_formats` is always empty. Adds `classic_reader:{url, read_along}`. Each EPUB also carries the consumer API's `read_along` summary (`docs/read-along.md`) with `manifest_url` under the account path below, and an imported alignment adds `read_along_audiobook:{id, title, progress}`; clients that do not know these fields ignore them. |
| `GET`, `PUT /preview/api/v1/library/:id/progress` | `Consumer::ProgressWriter`, unchanged rules. `{account, progress}`, `409 {account, error:"progress_conflict", progress}`, `422 invalid_progress`, `422 invalid_csrf`. |
| `GET /preview/api/v1/library/:id/assets/:asset_id/reading_order` | `{account, asset_id, format:"cbz", items}`; `403 cross_site_refused` for a cross-site fetch; `410 asset_unavailable`. |
| `GET /preview/api/v1/accounts/:account/library/:id/assets/:asset_id/read_along`, `…/read_along/resources/*path`, `…/read_along/audio/:audio_asset_id` | The read-along manifest, its listed EPUB entries and an imported alignment's audiobook files, exactly as `/read/:id/assets/:asset_id/read_along…` answers them, with every URL in the manifest under this account path. Same refusals and headers as the media route below. |
| `GET /preview/api/v1/accounts/:account/library/:id/assets/:asset_id` | The existing range-capable media response, refused `401 account_changed` when the path account is not the session's and `403 cross_site_refused` before the session is read. `Cross-Origin-Resource-Policy: same-origin`, `Referrer-Policy: no-referrer`, document sandbox policy. |
| `GET /preview/read/offline-worker.js` | The shared worker source (`apps/server/internal/gohttp/offline_worker.js`) with a configuration naming the two shells above, their `reads` path (`{prefix:"/preview/read", suffix:""}`), its own `cache` prefix and the SHA-256 of the bundle, stylesheet, fonts and reader engine it precaches. Registered with the scope `/preview/read/`. Account-free; 404 when the preview is off. Rails does not answer the Go worker's `/preview/offline-worker.js`. |

The Library shell's boot carries `reader_formats` and `offline` for compatibility with earlier
preview clients. Its optional `read` block points current clients to `/read`, with the same
vendored EPUB.js and PDF.js engines.

Offline copies saved through Rails live in their own `shelfarr-rails-preview-offline` database under the worker scope
`/preview/read/`, with worker caches named `shelfarr-rails-preview-offline.v1|<version>`; a deployment under a subpath uses
`shelfarr-rails-preview-offline|<subpath>/preview` and `shelfarr-rails-preview-offline.v1@<subpath>/preview|<version>`. The
experimental Go runtime keeps `shelfarr-go-preview-offline`, the scope `/preview/library/`, the worker
`/preview/offline-worker.js` and its `shelfarr-go-preview-offline.v1|` caches, and Rails never opens, releases or deletes
them. So two deployments, or the two runtimes, on one origin never see or delete each other's copies, and a Go worker or
bundle still installed in a browser cannot open a book saved through Rails. The reader and Downloads links of each runtime
name its own address, and each runtime's reader only accepts its own address form.

Offline access is tied to the Rails cookie session by an **offline marker**: a random, non-authenticating value in the cookie
`shelfarr_offline_<first 16 hex of SHA-256(mount)>` (named in the boot's `offline.continuity_cookie`), with `Path=<subpath>/preview`,
`SameSite=Lax`, `Secure` over HTTPS, readable by the page and lasting 400 days. Only Rails' answers to a session change or a
refusal set it, always to a new random value: starting a session (password, two-step code, single sign-on, sign-up), ending
one (sign-out, an expired or deleted session, a `session_id` that names no session, a session that ends while a request is
being created), and any page or API answer under `/preview` (other than the worker script) to a browser without a session, to
an account the allowlist does not name, or while the preview is off. Linking a single sign-on identity, failed sign-ins,
signed-in bootstraps and ordinary requests leave it alone. Each offline confirmation stores the marker the bootstrap echoed,
and the store compares it with the cookie when storage answers, both for the confirmation and for every read of saved books,
files and unfinished saves; Downloads and the offline reader show nothing from a read during which the cookie changed, and an
open offline page ends as soon as the browser reports a marker change (Cookie Store `change` event, compared with the cookie
without waiting for storage; browsers without that API recheck on focus, visibility and every 30 s). Since nothing ever sets an earlier value again, once the browser has received a sign-out, a sign-in to any
account or a refusal, the previous account's saved books stay hidden offline whether or not any page script ran, however slow
IndexedDB is, and whatever an earlier bootstrap answers late. A confirmation saved before the marker existed is honoured only
while the browser has no marker. The files stay, hidden, until that account confirms again online, which also sends any
waiting place. A refusal that arrives after a later sign-in replaces that sign-in's marker too, so that account's copies stay
hidden until its next page load confirms it again (fail-closed); a confirmation whose marker changes while it is being
written can report success but is never readable. The local
sign-in page (which also clears `/read`'s offline account, as before) and the allowlist 404 page still clear the stored
preview confirmation, but nothing depends on them finishing, and the single sign-on hand-off no longer waits for anything. A
change the browser cannot receive, because the server is unreachable or the session was ended elsewhere and the browser has
not contacted Rails since, leaves that account's own saved books readable on that browser until its offline window ends (at
most the session's remaining life, at most 30 days); so does a media request refused only because its file is gone. The Go
runtime does not use the marker: its boot names no cookie and its own sign-in and sign-out do not set it. A Go offline worker
still installed when the same origin moves to Rails therefore keeps answering `/preview/library/:id/read` and
`/preview/library/downloads` while the server is unreachable, with the Go app and the Go database, under the offline window
the Go runtime granted when it last confirmed that account. It never sees what was saved through Rails.
Turning the preview off leaves a dormant worker that answers when the server is unreachable.
The first page or API answer under the preview after that hides the saved books.

Read-along narration plays online when the EPUB's summary is `available` within the 32 MiB
text limit. Choose another listed file in the reader to open its narration. EPUB copies saved
in the experimental preview store have text only. Downloads saved in the installed reader
can include narration. See [Read-along](read-along.md) for its controls and saved-place rules.

## Installed reader upgrade

With `all` enabled, opening `/read` online enters the Library and `/read/:id` and
`/read/downloads` use the TypeScript reader and Downloads. Offline the existing
`/read-offline-worker.js` serves the new shell. The manifest identity, worker scope, media
cache keys, `shelfarr-offline` database and version, and progress outbox keys carry forward.
Saved copies open from the same storage. Visiting Library online confirms the account and
sends any waiting places with their original timestamps. The first launch after upgrading
needs a connection so the worker can update its saved shell.

| Before | After |
| --- | --- |
| `GET /read/offline/account` returns account, CSRF token and offline age at day granularity. | The original response stays available. `?continuity=1` also returns a browser marker and `offline_expires_in` in seconds, capped by the session and cookie expiry. A 401 from this check leaves the browser cookies alone. |
| `PUT /read/:id/reading_status` uses the session account. | The TypeScript reader supplies `X-Shelfarr-Account`. A supplied account that differs from the session returns 401 `account_changed` before any write. Older requests without the header still use their session account. |
| `/read/offline`, `/read/downloads` and `/read/:id` render the Rails reader. | They deliver an account-free TypeScript startup document. The reader loads publications and confirms the account over the existing `/read` endpoints. |
| Cached EPUBs from the experimental Rails preview use `/preview/read/`. | Existing copies remain accessible from Downloads. New downloads from `/read` use the established reader storage. |

The `/read` marker has its own cookie path under the deployment mount. Signing in or
signing out rotates it together with the preview marker. For a browser first upgrading an existing
session, the account endpoint can issue an initial marker under a separate cookie name.
A rotated marker always takes precedence over that initial value. Downloads only display
after the stored account and its confirmation match the current marker. Opening a downloaded
book online updates the saved copy with the latest confirmed account place.
When an account check confirms sign-out, the browser records that marker as refused across
tabs. A delayed response cannot confirm it again. A new sign-in supplies a fresh marker.
After reconnecting, the reader takes the saved place from the same publication response that
confirmed the book is available again.

TypeScript Library removal keeps the book's library files on disk. The classic disk deletion
action remains available with the classic interface. Safari and physical-device upgrade checks
are still pending.
