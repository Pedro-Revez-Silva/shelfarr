# frozen_string_literal: true

module Admin
  class AgentSetupController < BaseController
    before_action :private_response
    before_action :find_handoff, only: [ :handoff, :fulfill, :cancel ]

    def show
      return if open_web_app { web_preview_server_setup_path(mode: "agent") }

      @status = sessions.status
    end

    def create_session
      @started = sessions.start!(user: Current.user)
      @status = sessions.status
      render :show, status: :created
    end

    def destroy_session
      token = sessions.find_active(params[:id])
      return redirect_to(admin_setup_wizard_agent_path, alert: "That agent session has already ended.") unless token

      sessions.revoke!(token, actor: Current.user)
      redirect_to admin_setup_wizard_agent_path, notice: "Agent session ended. Its token no longer works."
    end

    def handoff
    end

    def fulfill
      return render(:handoff, status: :gone) unless @handoff.open?

      @handoff.fulfill!(params[:secret], actor: Current.user)
      redirect_to admin_setup_wizard_agent_path, notice: "#{@handoff.target_name} saved to Shelfarr. Your agent can see that it is set, but not the value."
    rescue AgentSecretHandoff::Rejected, AgentSecretHandoff::Unavailable => error
      @error = WebPreview::AdminSetup.redact(error.message, [ params[:secret].to_s ])
      render :handoff, status: :unprocessable_entity
    end

    def cancel
      @handoff.cancel!
      redirect_to admin_setup_wizard_agent_path, notice: "Request declined. Nothing was saved."
    end

    private

    def sessions
      @sessions ||= AgentConfig::Sessions.new(base_url: "#{request.base_url}#{request.script_name}")
    end

    def find_handoff
      @handoff = AgentSecretHandoff.find_by!(public_id: params[:public_id])
    end

    def private_response
      headers["Cache-Control"] = "private, no-store"
    end
  end
end
