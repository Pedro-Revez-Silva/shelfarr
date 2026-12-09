import { z } from "zod";
import type { ApiClient } from "../../api/client";
import { outcomeSchema } from "../contract";

const identifier = z.string().regex(/^[1-9]\d{0,18}$/);
const handoffId = z.string().regex(/^shh_[A-Za-z0-9]{1,40}$/);

export const agentCheckStatuses = ["healthy", "configured", "pending", "warning", "down"] as const;
export type AgentCheckStatus = (typeof agentCheckStatuses)[number];

export const agentCheckSchema = z.object({ id: z.string(), label: z.string(), status: z.enum(agentCheckStatuses), detail: z.string() });
export type AgentCheck = z.infer<typeof agentCheckSchema>;

export const agentSessionSchema = z.object({
  id: identifier,
  name: z.string(),
  token_prefix: z.string(),
  agent_setup: z.boolean(),
  owner: z.string(),
  expires_at: z.string().nullable(),
  last_used_at: z.string().nullable(),
  created_at: z.string(),
});
export type AgentSession = z.infer<typeof agentSessionSchema>;

export const agentHandoffSchema = z.object({
  handoff_id: handoffId,
  status: z.string(),
  target_kind: z.enum(["setting", "download_client"]),
  target_key: z.string(),
  target_record_id: z.string().optional(),
  target_name: z.string(),
  label: z.string(),
  hint: z.string().optional(),
  configured: z.boolean(),
  created_at: z.string().optional(),
  expires_at: z.string().optional(),
  fulfilled_at: z.string().nullable(),
  handoff_url: z.string().optional(),
});
export type AgentHandoff = z.infer<typeof agentHandoffSchema>;

export const agentActivitySchema = z.object({ id: identifier, action: z.string(), at: z.string(), actor: z.string(), summary: z.string() });
export type AgentActivity = z.infer<typeof agentActivitySchema>;

export const agentStartedSchema = z.object({
  session: agentSessionSchema,
  raw_token: z.string().min(1),
  mcp_url: z.string(),
  claude_code_command: z.string(),
  mcp_json: z.string(),
  starter_prompt: z.string(),
});
export type AgentStarted = z.infer<typeof agentStartedSchema>;

export const agentStatusSchema = z.object({
  account: identifier,
  mcp_url: z.string(),
  setup_completed: z.boolean(),
  checklist: z.array(agentCheckSchema),
  sessions: z.array(agentSessionSchema),
  pending_handoffs: z.array(agentHandoffSchema),
  recent_activity: z.array(agentActivitySchema),
  outcome: outcomeSchema.optional(),
  started: agentStartedSchema.optional(),
});
export type AgentStatus = z.infer<typeof agentStatusSchema>;

export const agentRejectedSchema = z.object({ account: identifier, error: z.literal("secret_rejected"), message: z.string() });
export type AgentRejected = z.infer<typeof agentRejectedSchema>;

export type FulfillAnswer = { kind: "saved"; status: AgentStatus } | { kind: "rejected"; message: string };

const account = (value: { account: string }) => value.account;
const BASE = "/admin/setup/agent";

export function agentStatus(api: ApiClient, signal?: AbortSignal): Promise<AgentStatus> {
  return api.request({ path: BASE, schema: agentStatusSchema, signal, account });
}

export function startAgentSession(api: ApiClient, signal?: AbortSignal): Promise<AgentStatus> {
  return api.request({ path: `${BASE}/sessions`, schema: agentStatusSchema, method: "POST", body: {}, signal, account });
}

export function endAgentSession(api: ApiClient, id: string, signal?: AbortSignal): Promise<AgentStatus> {
  return api.request({ path: `${BASE}/sessions/${encodeURIComponent(id)}`, schema: agentStatusSchema, method: "DELETE", signal, account });
}

export async function fulfillHandoff(api: ApiClient, id: string, secret: string, signal?: AbortSignal): Promise<FulfillAnswer> {
  const answer = await api.request<AgentStatus | AgentRejected>({
    path: `${BASE}/handoffs/${encodeURIComponent(id)}/fulfill`,
    schema: agentStatusSchema,
    rejection: agentRejectedSchema,
    method: "POST",
    body: { secret },
    signal,
    account,
  });
  return "error" in answer ? { kind: "rejected", message: answer.message } : { kind: "saved", status: answer };
}

export function cancelHandoff(api: ApiClient, id: string, signal?: AbortSignal): Promise<AgentStatus> {
  return api.request({ path: `${BASE}/handoffs/${encodeURIComponent(id)}/cancel`, schema: agentStatusSchema, method: "POST", body: {}, signal, account });
}
