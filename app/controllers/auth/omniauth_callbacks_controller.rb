# frozen_string_literal: true

module Auth
  class OmniauthCallbacksController < ApplicationController
    allow_unauthenticated_access only: %i[oidc failure]

    LINK_REFUSALS = {
      signed_out: "%{provider} was not linked because you are no longer signed in. Sign in and start linking again.",
      other_sign_in: "%{provider} was not linked because this browser is now signed in differently from when linking started. Nothing was changed.",
      expired: "That %{provider} link has expired or was already used. Nothing was changed; start linking again.",
      provider_changed: "Single sign-on settings changed while you were linking. Nothing was changed; start linking again."
    }.freeze

    def oidc
      link = link_attempts.land(params[:state]) { resume_session }
      return complete_oidc_link(link, request.env["omniauth.auth"]) if link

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
      failed = link_attempts.take_failure(params[OidcLinkFlow::FAILURE_PARAM]) { resume_session }
      return return_from_failed_link(failed) if failed

      redirect_to oidc_failure_redirect_path, alert: "SSO authentication failed: #{message}"
    end

    private

    def link_attempts
      @link_attempts ||= OidcLinkFlow.new(session)
    end

    def complete_oidc_link(verdict, auth_hash)
      return refuse_oidc_link(verdict) unless verdict.linkable?
      unless auth_hash
        verdict.attempt.refuse!("no_identity")
        return finish_oidc_link(verdict, :alert, "#{provider_name} did not send an identity. Nothing was changed.")
      end

      user = Current.user
      case verdict.attempt.claim_and_link!(user, provider: auth_hash["provider"], uid: auth_hash["uid"])
      when :linked
        ActivityTracker.track("user.oidc_linked", user: user)
        log_security_event("oidc_link.success", user)
        finish_oidc_link(verdict, :notice, "#{provider_name} is now linked to your account.")
      when :taken then finish_oidc_link(verdict, :alert, "That OIDC account is already linked to another Shelfarr user.")
      when :conflict then finish_oidc_link(verdict, :alert, "This Shelfarr account is already linked to a different OIDC identity.")
      else refuse_oidc_link(verdict.with(status: :expired))
      end
    rescue StandardError => e
      Rails.logger.error "[OIDC] Link error: #{e.class}"
      finish_oidc_link(verdict, :alert, "Shelfarr could not link #{provider_name}. Nothing was changed.")
    end

    def refuse_oidc_link(verdict)
      log_security_event("oidc_link.refused_#{verdict.status}", Current.user)
      finish_oidc_link(verdict, :alert, format(LINK_REFUSALS.fetch(verdict.status), provider: provider_name))
    end

    def return_from_failed_link(verdict)
      text = case verdict.reason
      when "access_denied" then "Linking #{provider_name} was cancelled. Nothing was changed."
      when OidcLinkFlow::STALE_LINK then format(LINK_REFUSALS.fetch(:expired), provider: provider_name)
      else "#{provider_name} did not link your account (#{verdict.reason}). Nothing was changed."
      end
      finish_oidc_link(verdict, :alert, text)
    end

    def finish_oidc_link(verdict, tone, message)
      response.headers["Cache-Control"] = "private, no-store"
      response.headers["Referrer-Policy"] = "no-referrer"
      user = Current.user
      return redirect_to(oidc_failure_redirect_path, alert: message) unless user
      return redirect_to(profile_path, tone => message) unless verdict.warm && WebPreview::Access.current.allows?(user)

      link_attempts.remember_outcome(user, tone == :notice ? "success" : "error", message)
      redirect_to web_preview_account_section_path(section: "security", anchor: "single-sign-on"), status: :see_other
    end

    def provider_name
      SettingsService.get(:oidc_provider_name, default: "SSO")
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
