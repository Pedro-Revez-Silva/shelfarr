# Agent-Assisted Setup & Configuration Exploration

> **Branch:** `explore/agent-assisted-setup` (branched from PR #702 at `36c273f7`)
> **Status:** Design exploration + working vertical-slice prototype

## 1. Why Rethink Shelfarr Setup Now?

Shelfarr currently exposes **151 settings** across **25 categories** (`SettingsService::DEFINITIONS`), **19 secret keys**, **19 environment-overridable keys**, **6 separate integration models** (`DownloadClient`, `DownloadRoutingRule`, `AcquisitionProvider`, `OwnedLibraryConnection`, `HardcoverConnection`, `KoboDevice`), and **16 connection probes** (`ServerSettings::Probe`).

By contrast, the current Setup Wizard (`app/services/setup_wizard.rb`) covers only **5 fixed steps** (`prowlarr`, `qbittorrent`, `folders`, `audiobookshelf`, `search`). Anyone running Jackett, Newznab, SABnzbd, NZBGet, Decypharr, Deluge, Transmission, Z-Library, Anna's Archive + FlareSolverr, Audible/Libation, Hardcover, Kobo, Discord/Telegram, OIDC, or download routing rules immediately falls into manual form-filling across dozens of settings cards.

At the same time, agent workflows have inverted how technical admins actually operate homelab stacks:

- Instead of clicking through forms, an admin tells their agent *"connect Shelfarr to my Prowlarr and qBittorrent, map `/downloads`, and check why health is degraded."*
- Today that only works via SSH, Docker exec, and Rails console—meaning the maintainer stops using the real onboarding path and the product never gets easier for everyone else.

**Core idea:** Turn *"let your agent configure and troubleshoot Shelfarr"* into a **first-class, safe, auditable product interface** built directly into Shelfarr—and power both the agent interface and the setup UI from the same backend validation, probe, and health primitives.

---

## 2. Comparing the Interface Options

| Approach | How the user uses it | Pros | Cons / Limits | Verdict |
| --- | --- | --- | --- | --- |
| **A. Native Streamable HTTP MCP (`/mcp`) + Reimagined Setup Wizard** | User clicks **Start Agent Setup** in Setup Wizard, pastes MCP config/prompt into Claude Code, Claude Desktop, Codex, OpenCode, Cursor, T3 Code, or ChatGPT MCP | Zero LLM keys or AI billing inside Shelfarr; user's agent can read their local `docker-compose.yml` / `.env` / sibling services *and* talk to Shelfarr simultaneously; zero extra containers; works over LAN/Tailscale/HTTPS | Requires user to already have an MCP-capable client | **Primary core** |
| **B. Out-of-Band Secret Handoff (inside the Setup Wizard)** | Agent asks for a key via tool call; Shelfarr renders a masked input card right in the Setup Wizard where the user types or 1Password-autofills directly into Shelfarr | API keys and passwords **never enter the LLM prompt, context, or chat log**; naturally pairs with 1Password Autofill; user still retains option to paste directly in chat for casual local keys | Requires browser tab open (already open during setup!) | **Signature UX differentiator** |
| **C. Zero-MCP Diagnostic/Setup Prompt Export** | One-click *"Copy setup/diagnostic prompt"* on failing health cards & settings sections | Works even for users pasting into plain ChatGPT/Claude web with no MCP support | Copy-paste loop; cannot apply changes automatically | **Great lightweight fallback** |
| **D. Built-in In-App Chat (BYOK / Ollama)** | Chat drawer directly inside Shelfarr Admin UI calling an OpenAI/Anthropic/Ollama endpoint | Zero external client setup for non-MCP users | Requires users to configure an LLM provider first (chicken-and-egg during initial setup!), cannot see the user's host `docker-compose.yml` or sibling containers | **Optional future layer** reusing the exact same `AgentConfig` Ruby tool registry |

---

## 3. What the Reimagined Setup Experience Looks Like

```mermaid
flowchart LR
  Start["Admin opens /server/setup"] --> Choice{"How to set up?"}
  Choice -->|"Set up with your AI agent"| Session["Start 2h scoped agent session\n(admin:configure token)"]
  Choice -->|"Configure step by step"| Manual["Existing 5-step manual wizard"]
  Session --> Connect["Copy MCP URL + token / CLI command\n+ starter prompt"]
  Connect --> Agent["User's Agent\n(Claude, Codex, Cursor, OpenCode, T3)"]
  Agent -->|"POST /mcp (JSON-RPC 2.0)"| Registry["Shelfarr AgentConfig Registry"]
  Registry --> Probe["ServerSettings::Probe &\nHealthCheckJob"]
  Registry --> Apply["ServerSettings::Change &\nFollowUp + ActivityLog"]
  Registry -->|"request_secret_from_user"| Handoff["Inline Secret Handoff Card\nin Setup Wizard"]
  Handoff -->|"User types / 1Password autofills\n(never sent to LLM)"| Apply
  Apply --> Board["Live Setup Progress Board\nupdates in real time"]
```

### User Journey (30 seconds to working stack)

1. **Open Setup Wizard (`/server/setup` or `/admin/setup_wizard`):**
   - Admin sees two clear modes: **Set up with your AI agent** and **Configure step by step**.
2. **Click "Start agent setup session":**
   - Shelfarr mints a short-lived (**2-hour**), revocable `APIToken` with scope `admin:configure` (strictly admin-only; never allowed on consumer device tokens).
   - The page displays copyable snippets tailored to the instance's actual URL:
     - **Claude Code** (`claude mcp add --transport http ...`)
     - **MCP JSON** (Codex / OpenCode / Cursor / Claude Desktop)
     - **Starter prompt** ready to paste into any agent chat.
3. **Watch the Live Setup Board as the agent works:**
   - The agent calls `inspect_instance` to see everything currently configured, missing, env-locked, or unhealthy in one round trip.
   - The agent interviews the user (or reads their local compose stack) and calls `probe_connection` before saving, getting Shelfarr's real Docker/localhost hints and discovered Audiobookshelf libraries.
   - Whenever an API key or password is needed, the agent can call `request_secret_from_user`. A masked password card immediately appears on the Setup Wizard screen (**"Saved directly to Shelfarr — never sent to your AI"**). The user autofills from 1Password and clicks **Save secret**; the agent receives only `{ status: "fulfilled", configured: true }` and immediately tests the connection.
   - Every change goes through Shelfarr's real `ServerSettings::Change`, `ServerSettings::FollowUp`, `DownloadClient`, and `ActivityLog` pipelines—the checklist cards flip green in real time alongside an audit feed of every change made.
4. **Finish & Revoke:**
   - The agent calls `complete_setup` (or the user clicks **End session & revoke token**), leaving zero standing agent credentials unless the admin explicitly creates a longer-lived `admin:configure` token later.

---

## 4. Coarse-Grained Tool Design (Why ~10 Tools Beat 151)

Exposing 151 individual settings endpoints wastes context and encourages fragile multi-step edits. Instead, `AgentConfig::Registry` exposes **10 intent-oriented tools** and **3 built-in MCP prompts**:

| Tool | Purpose | Backing Shelfarr Primitive |
| --- | --- | --- |
| `inspect_instance` | Single-shot snapshot of setup state, 6 `SystemHealth` services, configured categories, download clients, routing rules, path checks, env locks, and pending secret handoffs | `SetupWizard`, `SystemHealth`, `SettingsService`, `DownloadClient`, `DownloadRoutingRule`, `LibraryPathCheck` |
| `describe_configuration` | Self-describing schema for all 25 categories (or one category / `download_clients`), including types, defaults, descriptions, secret flags, and env-override status | `SettingsService::DEFINITIONS` |
| `diagnose` | Runs live `HealthCheckJob` checks + `LibraryPathCheck` + recent errors/activity logs with redacted diagnostics | `HealthCheckJob`, `LibraryPathCheck`, `ActivityLog` |
| `probe_connection` | Dry-run tests any of the 16 integration probes or a `DownloadClient` config without saving | `ServerSettings::Probe`, `DownloadClient#test_connection` |
| `apply_settings` | Transactional batch update with `dry_run: true` support, env-override protection, secret redaction, automatic follow-ups, and audit logging | `ServerSettings::Change`, `ServerSettings::FollowUp`, `ActivityLog` |
| `manage_download_clients` | List, upsert, test, or delete `DownloadClient` records (qBittorrent, SABnzbd, NZBGet, Decypharr, Deluge, Transmission) | `DownloadClient` |
| `manage_routing_rules` | List, create, or delete `DownloadRoutingRule` mappings | `DownloadRoutingRule` |
| `request_secret_from_user` | Creates a 15-minute single-use out-of-band secret handoff card in the Setup Wizard for any secret setting or download client credential | `AgentSecretHandoff` |
| `check_secret_request` | Checks whether a handoff is `pending`, `fulfilled`, or `cancelled` (never returns the secret value) | `AgentSecretHandoff` |
| `complete_setup` | Marks setup wizard complete and returns final health status | `SetupWizard.complete!` |

Built-in MCP Prompts:
- `guided-setup` — Interview, inspect, configure, test connections, check container paths, and finish setup.
- `troubleshoot-health` — Run diagnostics, explain degraded/down services in plain language, and apply verified fixes.
- `configure-download-routing` — Inspect indexers and download clients and configure format/protocol routing rules.

---

## 5. Security & Trust Boundaries

1. **Strict Scope & Admin Gate:** `/mcp` requires `Authorization: Bearer shf_...` with privileged scope `admin:configure`, an active non-deleted admin user, and rejects `consumer_device` tokens and legacy global tokens.
2. **Write-Only Secrets:** Tool outputs never include raw secret values. All messages, URLs, and errors pass through `WebPreview::SecretRedaction` and `WebPreview::AdminSetup.redact`.
3. **Zero Extra Secret Persistence:** `AgentSecretHandoff` stores only metadata and a SHA-256 token digest—never the submitted secret. Submitting the handoff writes directly to `SettingsService` or encrypted `DownloadClient` columns and marks the handoff `fulfilled`.
4. **Environment-Locked Settings Respected:** Keys overridden via `SHELFARR_SETTING_*` cannot be mutated by agents and are clearly flagged in `inspect_instance` and `describe_configuration`.
5. **Auditability & Ephemeral Sessions:** Setup sessions default to a 2-hour TTL, appear in the Setup Wizard with 1-click revocation, and record `ActivityLog` entries (`agent_session_started`, `agent_configured`, `agent_secret_fulfilled`) naming keys/targets only—never values.

---

## 6. Prototype Included on This Branch

This branch implements a working vertical slice so you can test the flow end-to-end with your own agent:

- **Backend:** `admin:configure` `APIToken` scope, `AgentSecretHandoff` migration/model, `AgentConfig::Registry` + 10 tools + 3 prompts, and native Streamable HTTP `POST /mcp` (`McpController`).
- **Setup Wizard UI:** Reimagined **Set up with your AI agent** mode inside the Warm setup page (`apps/web/src/server/setup/SetupPage.tsx` + `AgentSetupPanel.tsx`) and Classic fallback (`/admin/setup_wizard/agent` + `/admin/setup_wizard/secret_handoffs/:id`), with live polling checklist, copyable client configs/prompts, inline Secret Handoff cards, and 1-click revocation.
- **Verification:** Rails service/controller tests covering MCP JSON-RPC protocol, auth/scope/non-admin rejection, secret redaction, dry-run validation, out-of-band secret handoff, and Warm React UI tests.

---

## 7. Open Product Decisions Before Promoting Beyond Exploration

1. **Default first-run layout:** Should new installs land directly on a two-card chooser (*"Set up with your AI agent"* vs *"Configure step by step"*), or open step 1 with a prominent top banner/tab?
2. **MCP OAuth 2.1 / Dynamic Client Registration:** Today's spike uses a 2-hour Bearer setup token (instant, works with every CLI/IDE MCP client and local `http://` LAN installs). Adding MCP OAuth 2.1 (`/.well-known/oauth-protected-resource` + PKCE) on top of Shelfarr's existing auth would enable 1-click browser sign-in from hosted connectors like Claude Desktop/Web and ChatGPT over HTTPS—worth adding in Phase 2?
3. **Confirmation boundary for destructive actions:** Should deleting a download client, routing rule, or changing auth/security settings require an explicit browser approval card (just like Secret Handoff), or stay allowed under `admin:configure`?
4. **In-app assistant later:** If non-MCP homelab users ask for a built-in chat wizard, do we want an optional BYOK/Ollama chat drawer backed by this same `AgentConfig::Registry`, or keep Shelfarr 100% LLM-free and focus on MCP + copyable diagnostic prompts?
5. **Dogfooding & CLI wrapper:** Would a tiny `shelfarr mcp` / `npx` stdio bridge or `shelfarr-cli` wrapper be helpful for MCP clients that only speak stdio, or is Streamable HTTP enough now?
