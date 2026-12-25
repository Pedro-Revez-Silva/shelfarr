# frozen_string_literal: true

module AgentConfig
  class SecretRequests
    MAX_PENDING_PER_SESSION = 10

    def self.summary(handoff, context = nil)
      {
        handoff_id: handoff.public_id,
        status: handoff.effective_status,
        target_kind: handoff.target_kind,
        target_key: handoff.target_key,
        target_record_id: handoff.target_record_id&.to_s,
        target_name: handoff.target_name,
        label: handoff.label,
        hint: handoff.hint,
        configured: handoff.configured?,
        created_at: handoff.created_at&.iso8601,
        expires_at: handoff.expires_at&.iso8601,
        fulfilled_at: handoff.fulfilled_at&.iso8601,
        handoff_url: context&.handoff_url(handoff.public_id)
      }.compact.merge(fulfilled_at: handoff.fulfilled_at&.iso8601)
    end

    def initialize(context)
      @context = context
    end

    def request(target_kind:, target_key:, label: nil, hint: nil, target_record_id: nil)
      error = AgentSecretHandoff.target_error(target_kind, target_key, target_record_id)
      raise ToolFailure, error if error
      if context.api_token && AgentSecretHandoff.awaiting.where(api_token: context.api_token).count >= MAX_PENDING_PER_SESSION
        raise ToolFailure, "This session already has #{MAX_PENDING_PER_SESSION} secret requests waiting. Wait for the user or let them expire."
      end

      handoff = AgentSecretHandoff.new(user: context.user, api_token: context.api_token, target_kind: target_kind, target_key: target_key,
        target_record_id: target_record_id, hint: hint.presence)
      handoff.label = label.presence || handoff.target_name
      raise ToolFailure, handoff.errors.full_messages.to_sentence unless handoff.save

      {
        handoff_id: handoff.public_id,
        status: "pending",
        handoff_url: context.handoff_url(handoff.public_id),
        setup_url: context.setup_url,
        expires_at: handoff.expires_at.iso8601,
        instructions: "Ask the user to open handoff_url (or the Shelfarr setup page, where the request also appears) and enter the secret there. " \
          "The secret is saved straight to Shelfarr and never returned to you. Poll check_secret_request until status is fulfilled, then test the connection."
      }
    end

    def check(handoff_id)
      handoff = AgentSecretHandoff.find_by(public_id: handoff_id.to_s)
      raise ToolFailure, "No secret request has id #{handoff_id}" unless handoff

      self.class.summary(handoff).slice(:handoff_id, :status, :target_kind, :target_key, :target_record_id, :configured, :fulfilled_at, :expires_at)
    end

    private

    attr_reader :context
  end
end
