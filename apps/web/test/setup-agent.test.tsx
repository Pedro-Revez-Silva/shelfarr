import { afterEach, describe, expect, test } from "bun:test";
import { cleanup, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { agentStatusSchema, type AgentHandoff, type AgentStatus } from "../src/server/setup/agentApi";
import { setupStateSchema, type SetupState } from "../src/server/setup/contract";
import { ACCOUNT, FakeServer, renderApp, session, standardServer } from "./helpers";

afterEach(cleanup);

const ADMIN = { admin: { url: "/sub/admin" }, capabilities: { administrator: true, can_upload: true, single_sign_on: false, hardcover_personal_access: false } };
const RAW = "shf_rawTokenShownOnce1234567890";
const TYPED = "typed-secret-never-echoed";

const manualState = (): SetupState =>
  setupStateSchema.parse({
    account: ACCOUNT,
    step: "prowlarr",
    steps: [
      { id: "prowlarr", label: "Prowlarr" },
      { id: "qbittorrent", label: "qBittorrent" },
      { id: "folders", label: "Folders" },
      { id: "audiobookshelf", label: "Audiobookshelf" },
      { id: "search", label: "Search" },
    ],
    previous: null,
    last: false,
    completed: false,
    title: "Prowlarr",
    summary: "About prowlarr.",
    warnings: [],
    library_error: null,
    cards: [{ id: "prowlarr", phase: null, title: "prowlarr", summary: null, submit: "Test and continue", collapsed: false, fields: [{ key: "url", label: "Prowlarr address", description: "", input: "url", value: "" }] }],
  });

const handoff = (overrides: Partial<AgentHandoff> = {}): AgentHandoff => ({
  handoff_id: "shh_abcDEF123",
  status: "pending",
  target_kind: "setting",
  target_key: "prowlarr_api_key",
  target_name: "Prowlarr API Key",
  label: "Prowlarr API key",
  hint: "Settings > General",
  configured: false,
  created_at: "2026-12-09T10:00:00Z",
  expires_at: "2026-12-09T10:15:00Z",
  fulfilled_at: null,
  handoff_url: "http://shelf.test/admin/setup_wizard/secret_handoffs/shh_abcDEF123",
  ...overrides,
});

const status = (overrides: Partial<AgentStatus> = {}): AgentStatus => ({
  account: ACCOUNT,
  mcp_url: "http://shelf.test/mcp",
  setup_completed: false,
  checklist: [
    { id: "indexer", label: "Indexer", status: "healthy", detail: "Connection successful" },
    { id: "download_client", label: "Download client", status: "pending", detail: "Add qBittorrent, SABnzbd or another download client." },
  ],
  sessions: [],
  pending_handoffs: [],
  recent_activity: [],
  ...overrides,
});

const activeSession = { id: "7", name: "AI agent setup", token_prefix: "shf_rawToken", agent_setup: true, owner: "Admin", expires_at: "2026-12-09T12:00:00Z", last_used_at: null, created_at: "2026-12-09T10:00:00Z" };

function agentServer(current: () => AgentStatus): FakeServer {
  return standardServer()
    .on("GET", /\/api\/v1\/session$/, () => ({ body: session(ADMIN) }))
    .on("GET", /\/api\/v1\/admin\/setup(\?|$)/, () => ({ body: manualState() }))
    .on("GET", /\/api\/v1\/admin\/setup\/agent$/, () => ({ body: current() }));
}

describe("Agent-assisted setup in the Rails preview", () => {
  test("the fixtures match the agent contract", () => {
    for (const fixture of [status(), status({ sessions: [activeSession], pending_handoffs: [handoff()] })]) expect(agentStatusSchema.safeParse(fixture).success).toBe(true);
  });

  test("setup offers both modes and keeps the step by step wizard by default", async () => {
    const server = agentServer(() => status());
    const { router } = renderApp({ server, url: "/sub/preview/server/setup" });

    const modes = await screen.findByRole("navigation", { name: "How to set up" });
    expect(within(modes).getByRole("link", { name: /Configure step by step/ }).getAttribute("aria-current")).toBe("page");
    expect(await screen.findByRole("navigation", { name: "Setup steps" })).toBeTruthy();
    expect(server.called("GET", /\/admin\/setup\/agent$/)).toEqual([]);

    await userEvent.click(within(modes).getByRole("link", { name: /Set up with your AI agent/ }));

    expect(await screen.findByRole("heading", { name: "Let your AI agent set up Shelfarr", level: 3 })).toBeTruthy();
    expect(router.state.location.search).toEqual({ mode: "agent" });
    expect(screen.queryByRole("navigation", { name: "Setup steps" })).toBeNull();
    expect(within(screen.getByRole("navigation", { name: "How to set up" })).getByRole("link", { name: /Set up with your AI agent/ }).getAttribute("aria-current")).toBe("page");
    expect(screen.getByText("http://shelf.test/mcp")).toBeTruthy();
    expect(screen.getByText("Connection successful")).toBeTruthy();
    expect(screen.getByText("Not set up")).toBeTruthy();
  });

  test("starting a session shows the one-time connection snippets and does not keep the token", async () => {
    let current = status();
    const server = agentServer(() => current).on("POST", /\/admin\/setup\/agent\/sessions$/, () => {
      current = status({ sessions: [activeSession] });
      return {
        status: 201,
        body: {
          ...current,
          started: {
            session: activeSession,
            raw_token: RAW,
            mcp_url: "http://shelf.test/mcp",
            claude_code_command: `claude mcp add --transport http shelfarr http://shelf.test/mcp --header "Authorization: Bearer ${RAW}"`,
            mcp_json: JSON.stringify({ mcpServers: { shelfarr: { type: "http", url: "http://shelf.test/mcp", headers: { Authorization: `Bearer ${RAW}` } } } }, null, 2),
            starter_prompt: "Use the shelfarr MCP server. Start with inspect_instance.",
          },
        },
      };
    });
    renderApp({ server, url: "/sub/preview/server/setup?mode=agent" });

    await userEvent.click(await screen.findByRole("button", { name: "Start agent setup session" }));

    const started = await screen.findByRole("region", { name: "Session started" });
    expect(within(started).getByText(/claude mcp add --transport http shelfarr/).textContent).toContain(RAW);
    expect(server.called("POST", /\/admin\/setup\/agent\/sessions$/)[0]!.headers["x-csrf-token"]).toBe("token-123");
    await userEvent.click(within(started).getByRole("tab", { name: "MCP JSON" }));
    expect(within(started).getByRole("tab", { name: "MCP JSON" }).getAttribute("aria-selected")).toBe("true");
    expect(within(started).getByRole("tabpanel").textContent).toContain("mcpServers");
    await userEvent.click(within(started).getByRole("tab", { name: "Starter prompt" }));
    expect(within(started).getByRole("tabpanel").textContent).toContain("inspect_instance");
    expect(screen.getByRole("button", { name: "End session & revoke" })).toBeTruthy();

    await userEvent.click(within(started).getByRole("button", { name: "I have copied it" }));
    expect(screen.queryByRole("region", { name: "Session started" })).toBeNull();
    expect(document.body.textContent).not.toContain(RAW);
  });

  test("a pending secret is typed into Shelfarr, saved directly and never shown again", async () => {
    let current = status({ sessions: [activeSession], pending_handoffs: [handoff()] });
    const server = agentServer(() => current).on("POST", /\/admin\/setup\/agent\/handoffs\/shh_abcDEF123\/fulfill$/, () => {
      current = status({ sessions: [activeSession], recent_activity: [{ id: "1", action: "agent.secret_fulfilled", at: "2026-12-09T10:05:00Z", actor: "Admin", summary: "Secret saved for prowlarr_api_key" }] });
      return { body: { ...current, outcome: { tone: "success", message: "Saved to Shelfarr." } } };
    });
    renderApp({ server, url: "/sub/preview/server/setup?mode=agent" });

    const form = await screen.findByRole("form", { name: "Prowlarr API key" });
    expect(within(form).getByText(/Settings > General/)).toBeTruthy();
    expect(within(form).getByText(/never sent to your AI/)).toBeTruthy();
    const input = within(form).getByLabelText("Secret") as HTMLInputElement;
    expect(input.type).toBe("password");
    expect(input.getAttribute("autocomplete")).toBe("new-password");

    await userEvent.type(input, TYPED);
    await userEvent.click(within(form).getByRole("button", { name: "Save directly to Shelfarr" }));

    expect(await screen.findByText("Secret saved for prowlarr_api_key")).toBeTruthy();
    expect(server.called("POST", /\/fulfill$/)[0]!.body).toEqual({ secret: TYPED });
    await waitFor(() => expect(screen.queryByRole("form", { name: "Prowlarr API key" })).toBeNull());
    expect(screen.getByText("No secret requests are waiting.")).toBeTruthy();
    expect(document.body.innerHTML).not.toContain(TYPED);
  });

  test("a refused secret explains why, and a request can be declined", async () => {
    let current = status({ sessions: [activeSession], pending_handoffs: [handoff()] });
    const server = agentServer(() => current)
      .on("POST", /\/fulfill$/, () => ({ status: 422, body: { account: ACCOUNT, error: "secret_rejected", message: "Prowlarr API Key: must be valid" } }))
      .on("POST", /\/cancel$/, () => {
        current = status({ sessions: [activeSession] });
        return { body: current };
      });
    renderApp({ server, url: "/sub/preview/server/setup?mode=agent" });

    const form = await screen.findByRole("form", { name: "Prowlarr API key" });
    await userEvent.click(within(form).getByRole("button", { name: "Save directly to Shelfarr" }));
    expect((await within(form).findByRole("alert")).textContent).toBe("Enter the secret before saving it.");
    expect(server.called("POST", /\/fulfill$/)).toEqual([]);

    await userEvent.type(within(form).getByLabelText("Secret"), TYPED);
    await userEvent.click(within(form).getByRole("button", { name: "Save directly to Shelfarr" }));
    await waitFor(() => expect(within(form).getByRole("alert").textContent).toBe("Prowlarr API Key: must be valid"));

    await userEvent.click(within(form).getByRole("button", { name: "Decline" }));
    expect(await screen.findByText("No secret requests are waiting.")).toBeTruthy();
    expect(server.called("POST", /\/handoffs\/shh_abcDEF123\/cancel$/)).toHaveLength(1);
  });

  test("an active session can be ended and revoked in one click", async () => {
    let current = status({ sessions: [activeSession] });
    const server = agentServer(() => current).on("DELETE", /\/admin\/setup\/agent\/sessions\/7$/, () => {
      current = status();
      return { body: { ...current, outcome: { tone: "success", message: "Agent session ended." } } };
    });
    renderApp({ server, url: "/sub/preview/server/setup?mode=agent" });

    await userEvent.click(await screen.findByRole("button", { name: "End session & revoke" }));

    expect(await screen.findByText("No agent session is active.")).toBeTruthy();
    expect(server.called("DELETE", /\/sessions\/7$/)).toHaveLength(1);
    expect(screen.getByRole("button", { name: "Start agent setup session" })).toBeTruthy();
  });
});
