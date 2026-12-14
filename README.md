<p align="center">
  <img src="docs/logo.png" alt="Shelfarr" width="128" height="128">
</p>

<h1 align="center">Shelfarr</h1>

<p align="center">
  A self-hosted ebook and audiobook request and management system for the *arr ecosystem.
</p>

<p align="center">
  <a href="https://github.com/Pedro-Revez-Silva/shelfarr/blob/main/LICENSE">
    <img src="https://img.shields.io/github/license/Pedro-Revez-Silva/shelfarr" alt="License">
  </a>
  <a href="https://github.com/Pedro-Revez-Silva/shelfarr/actions/workflows/docker.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/Pedro-Revez-Silva/shelfarr/docker.yml?label=release" alt="Release Status">
  </a>
  <a href="https://github.com/Pedro-Revez-Silva/shelfarr/pkgs/container/shelfarr">
    <img src="https://img.shields.io/badge/ghcr.io-shelfarr-blue?logo=docker" alt="Docker Image">
  </a>
</p>

---

> [!WARNING]
> **Shelfarr 2.0 Beta is an early beta / test release.** The `v2` branch and the
> `ghcr.io/pedro-revez-silva/shelfarr-v2:beta` images are under active development: expect
> bugs, rough edges and breaking changes between builds. Back up Shelfarr's storage
> (`/rails/storage`) before you try it. The stable release is Shelfarr 1.x, on `main` and
> `ghcr.io/pedro-revez-silva/shelfarr:latest`.

Think Jellyseerr, but for books. Your users request ebooks and audiobooks; Shelfarr searches your indexers and direct sources, downloads the best release and delivers it to Audiobookshelf — the same request-and-automate workflow the video stack gets from Jellyseerr + Sonarr/Radarr.

<p align="center">
  <a href="https://shelfarr.org"><strong>Website</strong></a> &nbsp;·&nbsp;
  <a href="https://shelfarr.org/getting-started.html"><strong>Documentation</strong></a> &nbsp;·&nbsp;
  <a href="https://shelfarr.org/configuration.html">Settings Reference</a>
</p>

<p align="center">
  <img src="docs/screenshot-dashboard.png" alt="Shelfarr Dashboard" width="800">
</p>

## Features

- **Book Discovery** — Search millions of titles via Hardcover, Google Books, Open Library and the Deutsche Nationalbibliothek
- **Hardcover Discover, Reading Lists & Authors** — Browse trending books, releases, genres, public lists, and author catalogs; preview your Hardcover Want to Read shelf or lists and request what you choose; follow authors for new releases. Nothing is requested until you confirm a preview. See [Hardcover discovery, reading lists, and authors](docs/hardcover.md)
- **Smart Acquisition** — Search Prowlarr, Jackett or Newznab/NZBHydra2 indexers; download via qBittorrent, Decypharr, Deluge, Transmission, SABnzbd or NZBGet
- **Direct Downloads** — Ebooks and audiobooks from Anna's Archive, ebooks from Z-Library, and public-domain audiobooks from LibriVox — no torrent client needed
- **Auto-Selection & Format Preferences** — Pick the best release automatically, scored by your preferred formats, bitrate and language
- **Auto-Processing** — Rename and organize files with path/filename templates, then deliver to Audiobookshelf, BookOrbit or Grimmory watched folders
- **Library Sync** — Automatic Audiobookshelf, BookOrbit or Grimmory scans after downloads complete
- **Manual Uploads** — Upload your own files to fulfill a request, or add them directly to the library. For a failed standalone upload, administrators can open **Admin → Uploads → Upload Details** to select a local book of the same format or create one with corrected title/author, then retry. That choice is preserved across retries and bypasses automatic metadata matching. Uploads attached to requests or Audible imports cannot be reassigned here; uploads with reserved library files must use **Retry** to reconcile their existing destination first.
- **Multi-User** — Role-based access with user requests and admin controls
- **Authentication** — TOTP-based 2FA with backup codes, plus OIDC/SSO (Authentik, Authelia, Keycloak, etc.)
- **Notifications** — In-app, Discord, Telegram and webhook notifications for request events
- **Download Routing** — Route specific indexers to specific clients, with priority ordering
- **REST API** — Scoped, per-user API tokens under `/api/v1`
- **Send to Kobo (preview)** — Select acquired EPUBs for individual stock Kobo readers and download them on Wi-Fi sync. Replaces Store sync; physical-device compatibility testing is pending. See the [setup and testing guide](docs/kobo.md)
- **Custom Acquisition Providers** — Trusted HTTP providers can contribute search results and resolve selected items into direct, torrent or usenet artifacts
- **Third-Party Store Offers (Beta)** — Surface legitimate DRM-free editions from supported sellers without handling checkout or payment data
- **Audible Backup (Beta)** — Sync purchased Audible titles, explicitly queue a one-time backup of eligible existing purchases, optionally back up future purchases automatically, and import them through the separately packaged Libation companion

Books created solely for a failed upload are kept for retries. Replacing the match or deleting the unfinished upload removes that creation only if it is still unused and unacquired; existing or adopted books are preserved.

Manual upload recovery screenshots: [Desktop](docs/screenshot-upload-recovery.jpg) · [Mobile](docs/screenshot-upload-recovery-mobile.jpg).

### Beta integrations

The following integrations are opt-in and disabled by default:

- **Third-party stores** add a separate purchase-options section to a request. Shelfarr checks the seller's catalog, shows DRM-free formats, localized availability and an external purchase link, but never handles payment or treats an offer as a downloadable result. The first provider is eBooks.com. See [Third-party stores (Beta)](docs/drm-free-store-providers.md).
- **Audible Backup, powered by Libation** connects Shelfarr to an optional companion service running the unmodified, pinned [Libation](https://github.com/rmcrackan/Libation) CLI. Its Settings-style page separates Overview, Connection, Automation, and diagnostic Catalog concerns. After the first sync, Shelfarr asks whether to queue a conservative one-time backup of eligible existing purchases; the durable background batch and individual-title work are managed from the main Library while Libation processes one title at a time. Scheduled sync is optional, with a 24-hour default and an hourly option. Automatic backup for future purchases remains a separate opt-in. It is not an Audible store or general metadata provider. See [Audible Backup (Beta)](docs/audible-backup.md).

Both features are designed to preserve existing installations: upgrades add new, default-disabled configuration without changing existing providers or encryption keys. Review the linked guides before enabling a beta integration.

## Quick Start

### Docker (Recommended)

```bash
# 1. Create directory and download compose file
mkdir shelfarr && cd shelfarr
curl -O https://raw.githubusercontent.com/Pedro-Revez-Silva/shelfarr/v2/docker-compose.example.yml
mv docker-compose.example.yml docker-compose.yml

# 2. Edit docker-compose.yml with your paths
#    - /path/to/audiobooks → your Audiobookshelf audiobooks folder
#    - /path/to/ebooks → your Audiobookshelf ebooks folder
#    - /path/to/downloads → your download client's completed folder
#    - Optionally set SHELFARR_VERSION in .env to pin Shelfarr and its companion
#      (for GitHub release v2-YYYY.MM.DD.N-beta, use OCI version YYYY.MM.DD.N-beta)

# 3. Start
docker compose up -d
```

A secret key is auto-generated on first run and saved to the data volume.

Shelfarr 2.0 is published from the `v2` branch to its own image packages,
`ghcr.io/pedro-revez-silva/shelfarr-v2` and `ghcr.io/pedro-revez-silva/shelfarr-v2-libation`,
while it is in early beta under the `beta` tag. Treat these builds as test releases: expect
bugs and changes between builds. Shelfarr 1.x stays on `main` and on
`ghcr.io/pedro-revez-silva/shelfarr` and `ghcr.io/pedro-revez-silva/shelfarr-libation`;
servers following those images are never moved to 2.0. To move an existing 1.x server,
back up first and follow [Moving from Shelfarr 1.x to 2.0](docs/releases.md#moving-from-shelfarr-1x-to-20).

The Compose example sets `SOLID_QUEUE_IN_PUMA=1`. Puma starts one separate
`bin/jobs` supervisor for searches, downloads, and scheduled tasks, including
when multiple web workers are configured. It stops the supervisor on shutdown
or restart. If the supervisor exits unexpectedly, Puma shuts down too so the
container's restart policy can recover job processing. Unset this variable
when running `bin/jobs` as a separately managed service.

The current Compose example also starts the internal Audible Backup companion, powered by Libation. It stays idle until an administrator enables the beta integration, exposes no host port, and requires no Audible account for users who leave it disabled. Existing installations must merge the companion service and volumes from the current Compose example once before enabling Audible Backup; see the [Audible Backup guide](docs/audible-backup.md#existing-installations).

Visit `http://localhost:5056` — the first user to register becomes admin.

### Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `PUID` | `1000` | User ID for file permissions. Should match the owner of your mounted volumes |
| `PGID` | `1000` | Group ID for file permissions. Should match the group of your mounted volumes |
| `CHOWN_ON_START` | `auto` | Control startup ownership fixes for both standard containers. `auto` (default) adjusts only when needed, `always` fails on adjustment errors, and `never` skips `chown` calls for pre-permissioned/root-squashed volumes. The Audible companion still rejects group/world-accessible private state or credential/token files. |
| `TRUST_NFS_UID_SQUASH` | `false` | Set to `true` only on an NFS export using `all_squash` (remaps every client's UID to one shared identity — most NAS UIs expose this as something like "map all users") and that no untrusted client can mount. This does not prove a file was written by this container — it tells Shelfarr to trust that the export is effectively single-tenant so its ownership safety checks aren't defeated by the squash. |
| `SHELFARR_SETTING_ALLOW_NONATOMIC_NFS_DIRECTORY_PUBLICATION` | `false` | Allows directory imports, source cleanup, and library deletion when NFS rejects atomic no-replace renames. Enable only for a single-writer export. The fallback checks that the destination is absent before plain `rename(2)`, but NFS cannot make those two operations atomic; a concurrently created empty destination directory could be replaced. This can also be enabled under **Admin → Settings → Downloads → Output Paths**. |
| `HTTP_PORT` | `80` | Internal container port. Change if port 80 is in use (e.g., behind gluetun) |
| `TZ` | `UTC` | IANA time zone used for displayed timestamps (e.g., `America/New_York`) |
| `RAILS_MASTER_KEY` | Auto-generated | Encryption key for secrets. Auto-generated on first run if not set. `RAILS_MASTER_KEY_FILE` reads it from a file; see [Docker secrets](#docker-secrets) |
| `RAILS_RELATIVE_URL_ROOT` | `/` | Base path for running behind a reverse proxy at a sub-path (e.g., `/shelfarr`) |
| `SHELFARR_ALLOWED_HOSTS` | unset | Comma-separated public hostnames that may appear in an OIDC callback URL. When unset, the callback uses the request host, including `X-Forwarded-Host`. Set the hostnames registered with the identity provider so a forged host cannot receive the login code. |
| `SHELFARR_VERSION` | `beta` | Pin both Shelfarr 2.0 images to one OCI image version, without the Git tag's `v2-` prefix (for a GitHub release shown as `v2-YYYY.MM.DD.N-beta`, use `YYYY.MM.DD.N-beta`). `beta` follows Shelfarr 2.0 Beta builds; `latest` on the 2.0 packages follows stable 2.0 builds once 2.0 is promoted. Back up first and read [Releases and the beta channel](docs/releases.md) |
| `LIBATION_BOOKS_PATH` | Docker named volume | Optional host path for retained Audible backup copies; useful for large libraries |

Audible Backup additionally requires the audiobook output filesystem to support advisory locks, hard links within that same mount, and Unix mode changes. Keep Shelfarr's `.shelfarr-staging` directory on the audiobook output filesystem and run the documented preflight before connecting Audible. mergerfs/libfuse mounts with a `umask=` mode override need a compatible underlying bind or a coordinated mount correction; do not bypass the check. See the [Audible Backup storage requirements and filesystem preflight](docs/audible-backup.md#preflight-the-audiobook-filesystem).

Filesystem race defenses assume every process running as Shelfarr's `PUID` is trusted. A malicious process with the same UID can modify any library file that Shelfarr itself can modify; isolate untrusted download tools under a different UID and grant only the narrow shared-directory access they need.

FlareSolverr runs a browser against remote pages. If you enable it for Anna's Archive, isolate its container with egress rules that deny private, loopback, link-local, and cloud metadata networks; Shelfarr cannot validate browser subrequests made inside FlareSolverr.

Example with custom port:
```yaml
environment:
  - HTTP_PORT=8080
ports:
  - "5056:8080"  # Map to the custom port
```

Example running at a sub-path (e.g., behind a reverse proxy at `/shelfarr`):
```yaml
environment:
  - RAILS_RELATIVE_URL_ROOT=/shelfarr
```

#### Settings Environment Overrides

OIDC and webhook settings can be managed by environment variables. Use `SHELFARR_SETTING_` plus the uppercased setting key, for example `SHELFARR_SETTING_OIDC_CLIENT_SECRET` or `SHELFARR_SETTING_WEBHOOK_URL`.

Supported setting keys:

`oidc_enabled`, `oidc_auto_redirect`, `oidc_provider_name`, `oidc_issuer`, `oidc_client_id`, `oidc_client_secret`, `oidc_scopes`, `oidc_link_existing_users`, `oidc_auto_create_users`, `oidc_default_role`, `webhook_enabled`, `webhook_url`, `webhook_token`, `webhook_events`, `webhook_topic`.

Example with the client secret supplied by your deployment secret store:
```yaml
services:
  shelfarr:
    environment:
      SHELFARR_SETTING_OIDC_ENABLED: "true"
      SHELFARR_SETTING_OIDC_ISSUER: "https://auth.example.com"
      SHELFARR_SETTING_OIDC_CLIENT_ID: "shelfarr"
      SHELFARR_SETTING_OIDC_CLIENT_SECRET: "${OIDC_CLIENT_SECRET}"
```

The env value takes precedence while set and is cast using the setting type. Nothing is written back to the database; removing the variable falls back to the stored value, or the default if none exists. Env-managed keys are read-only in Admin -> Settings. Other settings are not overridable, and unsupported `SHELFARR_SETTING_*` variables are ignored with a boot-time warning.

Credential settings can be loaded from a file. See [Docker secrets](#docker-secrets).

#### Docker secrets

Credential environment variables can be loaded from a file, including a Docker secret. For a credential variable `NAME`, set `NAME_FILE` to the file path. Shelfarr reads that file once at startup and uses its contents as `NAME`, with one trailing newline removed.

`NAME_FILE` is available for:

- `SECRET_KEY_BASE`
- `RAILS_MASTER_KEY`
- `ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY`
- `ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY`
- `ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT`
- `SHELFARR_SETTING_OIDC_CLIENT_SECRET`
- `SHELFARR_SETTING_HARDCOVER_OAUTH_CLIENT_SECRET`
- `SHELFARR_SETTING_WEBHOOK_TOKEN`

Leave `NAME` unset when `NAME_FILE` is set. An empty `NAME` counts as unset, including a Compose entry such as `RAILS_MASTER_KEY=${RAILS_MASTER_KEY}` when the host variable is absent. The process user (`PUID` inside the container) must be able to read the file. Startup fails if `NAME` and `NAME_FILE` are both non-empty, or if the file is missing, not a regular file, or otherwise unreadable. When `SECRET_KEY_BASE` or any Active Record encryption key comes from a file, Shelfarr keeps those values and skips generating replacements. Provide all three encryption keys together. `SHELFARR_LIBATION_TOKEN_FILE` remains the Audible companion token path.

```yaml
secrets:
  oidc_client_secret:
    file: ./oidc_client_secret.txt

services:
  shelfarr:
    secrets:
      - oidc_client_secret
    environment:
      SHELFARR_SETTING_OIDC_ENABLED: "true"
      SHELFARR_SETTING_OIDC_ISSUER: "https://auth.example.com"
      SHELFARR_SETTING_OIDC_CLIENT_ID: "shelfarr"
      SHELFARR_SETTING_OIDC_CLIENT_SECRET_FILE: /run/secrets/oidc_client_secret
```

### Configuration

After logging in, go to **Admin → Settings**:

| Setting | Description |
|---------|-------------|
| Indexer | Prowlarr, Jackett or Newznab/NZBHydra2 URL + API key for searches |
| Download Clients | qBittorrent, Decypharr, Deluge, Transmission, SABnzbd or NZBGet (Admin → Download Clients) |
| Output Paths | Where to place completed audiobooks/ebooks |
| Library Platform | Audiobookshelf URL + API key, or BookOrbit/Grimmory URL + username/password for library integration (optional) |

The save bar stays visible as you scroll. Preferences save automatically and show **Saved** when complete; connection details and fields marked **Requires Save All** need **Save All**. Unused direct sources start collapsed—open their heading to configure them. Downloads lists output paths first, with polling and retry options under **Advanced download settings**.

When cancelling a failed library import, Shelfarr removes partial files only when it can verify a private publication inode and unchanged content. Reference links, shared hardlinks, legacy entries without that provenance, and files it cannot verify within the cleanup read budget are retained; their paths are logged for manual review. The read budget is shared across a cancellation batch to limit time spent reading media while a database write transaction is open. A single filesystem call can still block on a slow or unavailable mount. An unresolved quarantine or filesystem error keeps the recovery journal and blocks cancellation. Explicitly deleting an acquired book's library files uses its recorded library ownership instead.

Only the selected indexer and library platform's credentials are shown. Switching providers preserves stored credentials and any unfinished draft for the other provider. **Save All** saves the active provider's draft; switch back to save a draft for another provider. Custom indexer categories appear when Search Scope is **Custom**. Without JavaScript, provider fields and settings sections remain available and all changes require **Save All**.

See the [settings overview](docs/screenshot-settings.jpg) and [mobile save feedback](docs/screenshot-settings-mobile.jpg).

📖 **[Read the docs](https://shelfarr.org/getting-started.html)** for a full install and setup walkthrough, plus a **[settings reference](https://shelfarr.org/configuration.html)** describing every option, its type and default.

### OIDC/SSO Setup

Shelfarr supports OpenID Connect for single sign-on with identity providers like Authentik, Authelia, Keycloak, and others.

1. Create an OIDC client in your identity provider:
   - **Redirect URI**: `http://your-shelfarr-url/auth/oidc/callback`
     (include the application prefix when set, for example `https://your-shelfarr-url/books/auth/oidc/callback` with `RAILS_RELATIVE_URL_ROOT=/books`)
   - Set `SHELFARR_ALLOWED_HOSTS` to that callback hostname (and any other hostname you serve). Without it, OmniAuth uses the request host.
   - **Scopes**: `openid profile email`

2. In **Admin → Settings → OIDC/SSO Authentication**:
   - Enable OIDC
   - Enter your provider's issuer URL (e.g., `https://auth.example.com`)
   - Enter the client ID and secret from step 1
   - Optionally enable auto-creation of new users

| Setting | Description |
|---------|-------------|
| Oidc Enabled | Enable/disable SSO login |
| Oidc Provider Name | Label shown on login button (e.g., "Authentik") |
| Oidc Issuer | Your identity provider's issuer URL |
| Oidc Client Id | Client ID from your provider |
| Oidc Client Secret | Client secret from your provider |
| Oidc Auto Create Users | Auto-create accounts on first login |
| Oidc Default Role | Role for auto-created users (user/admin) |

## Integrations

| Service | Purpose |
|---------|---------|
| **Open Library** / **Google Books** / **Hardcover** / **Deutsche Nationalbibliothek** | Book metadata and search |
| **Hardcover** | Discovery, Want to Read and list sync, author monitoring ([guide](docs/hardcover.md)) |
| **Prowlarr** / **Jackett** / **NZBHydra2** | Indexer management |
| **qBittorrent**, **Decypharr**, **Deluge**, **Transmission** | Torrent downloads |
| **SABnzbd**, **NZBGet** | Usenet downloads |
| **Anna's Archive** | Direct ebook and audiobook downloads |
| **Z-Library** | Direct ebook downloads |
| **LibriVox** | Public-domain audiobook downloads |
| **eBooks.com** *(Beta)* | External DRM-free ebook offers; checkout remains with the seller |
| **Libation** *(Beta)* | Optional Audible owned-library backup companion |
| **Audiobookshelf** / **BookOrbit** / **Grimmory** | Library management |
| **Discord** / **Telegram** / **Webhooks** | Notifications |

## Requirements

- Docker
- At least one way to find books:
  - An indexer — Prowlarr, Jackett or Newznab/NZBHydra2 — plus a download client (qBittorrent, Decypharr, Deluge, Transmission, SABnzbd or NZBGet), **and/or**
  - A direct source — Anna's Archive (ebooks and audiobooks), Z-Library (ebooks), or LibriVox (audiobooks), **and/or**
  - The beta eBooks.com store integration for external purchase and manual import of DRM-free ebooks
- Audiobookshelf, BookOrbit or Grimmory (optional, for library integration)

Audible Backup is independent of request acquisition: the optional Libation companion can preserve titles already owned by the connected Audible account without configuring an indexer or store provider.

BookOrbit support uses BookOrbit's current `/api/v1` endpoints for library listing, inventory sync, and scan triggers. Shelfarr still delivers files through configured output paths; direct Book Dock upload/finalize is not implemented because BookOrbit does not currently publish a stable external API for that workflow.

Grimmory support uses Grimmory's `/api/v1` endpoints for library listing, inventory sync and refresh triggers. Shelfarr delivers files to its configured output paths and asks Grimmory to rescan; Grimmory BookDrop upload/finalize is not used.

## Development

```bash
# Install Ruby 3.3.13 via rbenv and the image validation dependency
brew install rbenv ruby-build vips
rbenv install 3.3.13

# Clone and setup
git clone https://github.com/Pedro-Revez-Silva/shelfarr.git
cd shelfarr
bundle install
bin/rails db:setup

# Start development server
bin/dev
```

### Local Quality Gate

The repo includes a lightweight local quality gate powered by `lefthook`.

```bash
# Install hooks
bundle exec lefthook install

# Quiet staged-file check plus the 90% coverage gate used by pre-commit
bin/quality commit --staged

# Quiet full check plus coverage gate used by pre-push
bin/quality push

# Run coverage on demand
bin/quality coverage
bin/quality coverage --staged

# Run targeted mutation testing on covered service/model tests
bin/quality mutant --all
bin/quality mutant SettingsService*

# Run the full repo sweep
bin/quality deep
```

Passing runs stay quiet. On failure, the command prints only the relevant tool output.

Mutation testing is opt-in per test class. Add `cover "YourConstant*"` to logic-heavy Minitest classes you want `mutant` to evaluate.

## License

[GPL-3.0](LICENSE)
