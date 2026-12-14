# frozen_string_literal: true

class WebPreview::Admin::SetupAgentController < WebPreview::Admin::BaseController
  def show
    render json: answer
  end

  def create_session
    started = sessions.start!(user: Current.user)
    render json: answer(started: started), status: :created
  end

  def destroy_session
    token = sessions.find_active(params[:id]) or return render_error("not_found", :not_found)

    sessions.revoke!(token, actor: Current.user)
    render json: answer(outcome: success("Agent session ended. Its token no longer works."))
  end

  def fulfill_handoff
    handoff = AgentSecretHandoff.find_awaiting(params[:public_id]) or return render_error("not_found", :not_found, message: "This request has expired or was already answered.")
    secret = params[:secret]
    return render_error("invalid_request", :bad_request, message: "Send the secret as text") unless secret.is_a?(String)

    handoff.fulfill!(secret, actor: Current.user)
    render json: answer(outcome: success("Saved to Shelfarr. Your agent can see that it is set, but not the value."))
  rescue AgentSecretHandoff::Rejected, AgentSecretHandoff::Unavailable => error
    render json: { account: web_preview_account_id, error: "secret_rejected", message: WebPreview::AdminSetup.redact(error.message, [ secret ]) }, status: :unprocessable_entity
  end

  def cancel_handoff
    handoff = AgentSecretHandoff.find_awaiting(params[:public_id]) or return render_error("not_found", :not_found)

    handoff.cancel!
    render json: answer(outcome: success("Request declined. Nothing was saved."))
  end

  private

  def sessions
    @sessions ||= AgentConfig::Sessions.new(base_url: "#{request.base_url}#{request.script_name}")
  end

  def answer(**extra)
    { account: web_preview_account_id, **sessions.status, **extra }
  end
end
