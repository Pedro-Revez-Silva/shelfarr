import { useId, useState, type FormEvent } from "react";
import { isApiError, unconfirmed } from "../../api/errors";
import { CopyButton } from "../../components/PersonalSettings";
import { Time } from "../../components/requestText";
import { ErrorPanel, Loading } from "../../components/States";
import { SettingsCard } from "../primitives";
import type { AgentActivity, AgentCheck, AgentCheckStatus, AgentHandoff, AgentSession, AgentStarted } from "./agentApi";
import { useAgentStatus, useCancelHandoff, useEndAgentSession, useFulfillHandoff, useStartAgentSession } from "./agentQueries";

const STATUS_TEXT: Record<AgentCheckStatus, string> = {
  healthy: "Healthy",
  configured: "Configured",
  pending: "Not set up",
  warning: "Needs attention",
  down: "Down",
};

type SnippetId = "claude" | "json" | "prompt";
const SNIPPETS: { id: SnippetId; label: string }[] = [
  { id: "claude", label: "Claude Code" },
  { id: "json", label: "MCP JSON" },
  { id: "prompt", label: "Starter prompt" },
];

export function agentFailureText(error: unknown): string {
  if (unconfirmed(error)) return "Shelfarr could not confirm whether this worked. Refresh to see what the server has.";
  if (isApiError(error) && error.kind === "not_found") return "This is no longer available. Refresh to see what the server has.";
  return "The server did not accept this. Nothing was changed; refresh and try again.";
}

export function AgentSetupPanel() {
  const status = useAgentStatus();
  const start = useStartAgentSession();
  const [started, setStarted] = useState<AgentStarted | null>(null);

  if (!status.data) {
    return status.isError ? <ErrorPanel error={status.error} onRetry={() => void status.refetch()} /> : <Loading label="Loading agent setup…" />;
  }

  const data = status.data;
  const begin = () => {
    start.mutate(undefined, { onSuccess: (answer) => setStarted(answer.started ?? null) });
  };

  return (
    <div className="agent-setup">
      <SettingsCard
        id="agent-connect"
        headingId="agent-connect-heading"
        title="Let your AI agent set up Shelfarr"
        summary="Start a short session, paste the connection into Claude Code, Codex, Cursor, OpenCode or any MCP client, and watch the checklist below as your agent configures and tests Shelfarr."
      >
        <p className="field-hint">
          MCP address: <code>{data.mcp_url}</code>. Sessions end after 2 hours, and you can end one at any time.
        </p>
        <div className="settings-card-actions">
          <button type="button" className="button button--primary" aria-busy={start.isPending} disabled={start.isPending} onClick={begin}>
            {start.isPending ? "Starting…" : data.sessions.length > 0 ? "Start another session" : "Start agent setup session"}
          </button>
        </div>
        {start.isError ? (
          <p className="form-error" role="alert">
            {agentFailureText(start.error)}
          </p>
        ) : null}
        {started ? <StartedSession started={started} onDismiss={() => setStarted(null)} /> : null}
      </SettingsCard>
      <Checklist checks={data.checklist} polling={data.sessions.length > 0} refreshing={status.isFetching} onRefresh={() => void status.refetch()} />
      <PendingSecrets handoffs={data.pending_handoffs} />
      <Sessions sessions={data.sessions} />
      <Activity entries={data.recent_activity} />
    </div>
  );
}

function StartedSession({ started, onDismiss }: { started: AgentStarted; onDismiss: () => void }) {
  const [shown, setShown] = useState<SnippetId>("claude");
  const id = useId();
  const text: Record<SnippetId, string> = { claude: started.claude_code_command, json: started.mcp_json, prompt: started.starter_prompt };
  return (
    <div className="agent-started" role="region" aria-labelledby={`${id}-heading`}>
      <h4 id={`${id}-heading`}>Session started</h4>
      <p className="warning">This token is shown only once. Copy what your agent needs now; Shelfarr will not show it again.</p>
      <div role="tablist" aria-label="How to connect" className="agent-tabs">
        {SNIPPETS.map((snippet) => (
          <button
            key={snippet.id}
            type="button"
            role="tab"
            id={`${id}-${snippet.id}-tab`}
            aria-selected={shown === snippet.id}
            aria-controls={`${id}-${snippet.id}-panel`}
            className={shown === snippet.id ? "button button--primary" : "button"}
            onClick={() => setShown(snippet.id)}
          >
            {snippet.label}
          </button>
        ))}
      </div>
      <div role="tabpanel" id={`${id}-${shown}-panel`} aria-labelledby={`${id}-${shown}-tab`} className="agent-snippet">
        <pre>
          <code>{text[shown]}</code>
        </pre>
        <div className="form-actions">
          <CopyButton text={text[shown]} label={`Copy ${SNIPPETS.find((snippet) => snippet.id === shown)?.label ?? ""}`} />
          <button type="button" className="button button--subtle" onClick={onDismiss}>
            I have copied it
          </button>
        </div>
      </div>
    </div>
  );
}

function Checklist({ checks, polling, refreshing, onRefresh }: { checks: AgentCheck[]; polling: boolean; refreshing: boolean; onRefresh: () => void }) {
  return (
    <SettingsCard id="agent-checklist" headingId="agent-checklist-heading" title="Setup progress" summary={polling ? "Updates every few seconds while an agent session is active." : undefined}>
      <ul className="agent-checklist">
        {checks.map((check) => (
          <li key={check.id} className={`agent-check agent-check--${check.status}`}>
            <span className="agent-check-status">
              <span className="health-dot" aria-hidden="true" />
              {STATUS_TEXT[check.status]}
            </span>
            <span className="agent-check-label">{check.label}</span>
            <span className="field-hint">{check.detail}</span>
          </li>
        ))}
      </ul>
      <div className="settings-card-actions">
        <button type="button" className="button button--subtle" aria-busy={refreshing} onClick={onRefresh}>
          Refresh
        </button>
      </div>
    </SettingsCard>
  );
}

function PendingSecrets({ handoffs }: { handoffs: AgentHandoff[] }) {
  return (
    <SettingsCard
      id="agent-secrets"
      headingId="agent-secrets-heading"
      title="Secret requests"
      summary="When your agent needs an API key or password, it asks here. What you type is saved directly to Shelfarr and is never sent to your AI."
    >
      {handoffs.length === 0 ? (
        <p className="field-hint">No secret requests are waiting.</p>
      ) : (
        <ul className="record-list">
          {handoffs.map((handoff) => (
            <li key={handoff.handoff_id} className="record">
              <SecretRequest handoff={handoff} />
            </li>
          ))}
        </ul>
      )}
    </SettingsCard>
  );
}

function SecretRequest({ handoff }: { handoff: AgentHandoff }) {
  const fulfill = useFulfillHandoff();
  const decline = useCancelHandoff();
  const [secret, setSecret] = useState("");
  const [problem, setProblem] = useState<string | null>(null);
  const id = useId();
  const busy = fulfill.isPending || decline.isPending;

  const submit = (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (secret === "") {
      setProblem("Enter the secret before saving it.");
      return;
    }
    setProblem(null);
    fulfill.mutate(
      { id: handoff.handoff_id, secret },
      {
        onSuccess: (answer) => {
          setSecret("");
          if (answer.kind === "rejected") setProblem(answer.message);
        },
        onError: (error) => setProblem(agentFailureText(error)),
      },
    );
  };

  return (
    <form className="record-form agent-secret" method="post" noValidate onSubmit={submit} aria-labelledby={`${id}-label`}>
      <h4 id={`${id}-label`}>{handoff.label}</h4>
      <p className="field-hint">
        For {handoff.target_name}
        {handoff.hint ? `. ${handoff.hint}` : ""}
        {handoff.expires_at ? (
          <>
            {" "}· Expires <Time iso={handoff.expires_at} relative />
          </>
        ) : null}
      </p>
      <div className="field">
        <label htmlFor={`${id}-secret`}>Secret</label>
        <input
          id={`${id}-secret`}
          name="secret"
          type="password"
          autoComplete="new-password"
          spellCheck={false}
          value={secret}
          aria-describedby={`${id}-note`}
          onChange={(event) => setSecret(event.target.value)}
        />
        <p id={`${id}-note`} className="field-hint">
          Saved directly to Shelfarr — never sent to your AI. Your agent only learns that it is set.
        </p>
      </div>
      {problem ? (
        <p className="form-error" role="alert">
          {problem}
        </p>
      ) : null}
      <div className="form-actions">
        <button type="submit" className="button button--primary" disabled={busy} aria-busy={fulfill.isPending}>
          {fulfill.isPending ? "Saving…" : "Save directly to Shelfarr"}
        </button>
        <button
          type="button"
          className="button button--subtle"
          disabled={busy}
          onClick={() => decline.mutate(handoff.handoff_id, { onError: (error) => setProblem(agentFailureText(error)) })}
        >
          Decline
        </button>
      </div>
    </form>
  );
}

function Sessions({ sessions }: { sessions: AgentSession[] }) {
  const end = useEndAgentSession();
  return (
    <SettingsCard id="agent-sessions" headingId="agent-sessions-heading" title="Agent sessions">
      {sessions.length === 0 ? (
        <p className="field-hint">No agent session is active.</p>
      ) : (
        <ul className="record-list">
          {sessions.map((session) => (
            <li key={session.id} className="record agent-session">
              <span>
                <strong>{session.name}</strong> · <code>{session.token_prefix}…</code>
                {session.expires_at ? (
                  <>
                    {" "}· Ends <Time iso={session.expires_at} relative />
                  </>
                ) : null}
                {session.last_used_at ? (
                  <>
                    {" "}· Last used <Time iso={session.last_used_at} relative />
                  </>
                ) : null}
              </span>
              <button type="button" className="button" disabled={end.isPending} onClick={() => end.mutate(session.id)}>
                End session &amp; revoke
              </button>
            </li>
          ))}
        </ul>
      )}
      {end.isError ? (
        <p className="form-error" role="alert">
          {agentFailureText(end.error)}
        </p>
      ) : null}
    </SettingsCard>
  );
}

function Activity({ entries }: { entries: AgentActivity[] }) {
  return (
    <SettingsCard id="agent-activity" headingId="agent-activity-heading" title="Recent agent activity">
      {entries.length === 0 ? (
        <p className="field-hint">Nothing yet.</p>
      ) : (
        <ul className="agent-activity">
          {entries.map((entry) => (
            <li key={entry.id}>
              <Time iso={entry.at} relative /> · <span>{entry.summary}</span>
            </li>
          ))}
        </ul>
      )}
    </SettingsCard>
  );
}
