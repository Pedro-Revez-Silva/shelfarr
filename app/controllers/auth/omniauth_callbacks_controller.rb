# frozen_string_literal: true

module Auth
  class OmniauthCallbacksController < ApplicationController
    allow_unauthenticated_access only: %i[oidc failure]

    def oidc
      attempt = request.env[OidcLinkFlow::ATTEMPT_ENV]
      return complete_oidc_link(attempt) if attempt
      return refuse_pre_release_link if link_attempts.legacy_return?(params[:state])

      auth_hash = request.env["omniauth.auth"]

      unless auth_hash
        redirect_to oidc_failure_redirect_path, alert: "Authentication failed: No data received from provider"
        return
      end

      user = User.from_oidc(auth_hash)

      if user
        complete_oidc_login(user, auth_hash)
      else
        handle_oidc_failure("User not found. Contact an administrator to create your account or enable auto-registration.")
      end
    rescue StandardError => e
      Rails.logger.error "[OIDC] Authentication error: #{e.message}"
      Rails.logger.error e.backtrace.first(10).join("\n")
      handle_oidc_failure("Authentication error: #{e.message}")
    end

    def failure
      message = params[:message] || "Unknown error"
      Rails.logger.warn "[OIDC] Authentication failed: #{message}"
      redirect_to oidc_failure_redirect_path, alert: "SSO authentication failed: #{message}"
    end

    private

    def link_attempts
      @link_attempts ||= OidcLinkFlow.new(session)
    end

    def complete_oidc_link(attempt)
      result = link_attempts.complete(attempt, request.env["omniauth.auth"]) { resume_session }
      ActivityTracker.track("user.oidc_linked", user: Current.user) if result.outcome == :linked
      log_security_event(result.outcome == :linked ? "oidc_link.success" : "oidc_link.#{result.outcome}", Current.user)
      receipt = result.receipt ? { OidcLinkFlow::RESULT_PARAM => result.receipt } : {}
      redirect_to oidc_link_result_path(receipt), status: :see_other
    end

    def refuse_pre_release_link
      log_security_event("oidc_link.refused_pre_release", resume_session&.user)
      message = format(OidcLinkFlow::REFUSALS.fetch("expired"), provider: SettingsService.get(:oidc_provider_name, default: "SSO"))
      redirect_to(Current.user ? profile_path : oidc_failure_redirect_path, alert: message)
    end

    def complete_oidc_login(user, auth_hash)
      if user.locked?
        log_security_event("oidc_login.blocked_locked", user)
        redirect_to oidc_failure_redirect_path, alert: "Account is locked. Try again in #{user.unlock_in_words}."
        return
      end

      # OIDC users skip 2FA (they're already authenticated via SSO)
      user.reset_failed_logins!
      start_new_session_for(user)

      ActivityTracker.track("user.oidc_login", user: user)
      log_security_event("oidc_login.success", user)

      provider_name = SettingsService.get(:oidc_provider_name, default: "SSO")
      redirect_to after_authentication_url, notice: "Signed in via #{provider_name}"
    end

    def handle_oidc_failure(message)
      redirect_to oidc_failure_redirect_path, alert: message
    end

    def log_security_event(event_type, user = nil)
      details = {
        event: event_type,
        ip: request.remote_ip,
        user_agent: request.user_agent,
        timestamp: Time.current.iso8601
      }
      details[:user_id] = user.id if user
      details[:username] = user&.username

      Rails.logger.info "[Security] #{event_type}: #{details.to_json}"
    end

    def oidc_failure_redirect_path
      SettingsService.oidc_auto_redirect? ? new_session_path(local: 1) : new_session_path
    end
  end
end
