import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { useServices } from "../../services";
import { useIsAdministrator, useServerKeys } from "../queries";
import * as agentApi from "./agentApi";
import type { AgentStatus } from "./agentApi";
import { useSetupKeys } from "./queries";

export const AGENT_POLL_MS = 3_000;

export function useAgentKeys() {
  return { status: [...useSetupKeys().root, "agent"] as const };
}

export function useAgentStatus() {
  const { api } = useServices();
  const keys = useAgentKeys();
  return useQuery({
    queryKey: keys.status,
    queryFn: ({ signal }) => agentApi.agentStatus(api, signal),
    enabled: useIsAdministrator(),
    refetchOnWindowFocus: false,
    refetchInterval: (query) => ((query.state.data?.sessions.length ?? 0) > 0 ? AGENT_POLL_MS : false),
  });
}

function useAgentWrite<Input, Answer>(write: (input: Input) => Promise<Answer>, answered: (answer: Answer) => AgentStatus | null) {
  const { guard } = useServices();
  const keys = useAgentKeys();
  const setupKeys = useSetupKeys();
  const serverKeys = useServerKeys();
  const client = useQueryClient();
  return useMutation({
    mutationFn: write,
    onSuccess: (answer) => {
      if (!guard.isActive()) return;
      const next = answered(answer);
      if (next) client.setQueryData(keys.status, next);
      void client.invalidateQueries({ queryKey: setupKeys.root, predicate: (query) => query.queryKey.at(-1) !== "agent" });
      for (const queryKey of [serverKeys.settings, serverKeys.overview]) void client.invalidateQueries({ queryKey });
    },
  });
}

function withoutToken(status: AgentStatus): AgentStatus {
  const copy = { ...status };
  delete copy.started;
  return copy;
}

export function useStartAgentSession() {
  const { api } = useServices();
  return useAgentWrite(() => agentApi.startAgentSession(api), withoutToken);
}

export function useEndAgentSession() {
  const { api } = useServices();
  return useAgentWrite((id: string) => agentApi.endAgentSession(api, id), (answer) => answer);
}

export function useFulfillHandoff() {
  const { api } = useServices();
  return useAgentWrite(
    ({ id, secret }: { id: string; secret: string }) => agentApi.fulfillHandoff(api, id, secret),
    (answer) => (answer.kind === "saved" ? answer.status : null),
  );
}

export function useCancelHandoff() {
  const { api } = useServices();
  return useAgentWrite((id: string) => agentApi.cancelHandoff(api, id), (answer) => answer);
}
