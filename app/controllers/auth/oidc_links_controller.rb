# frozen_string_literal: true

module Auth
  class OidcLinksController < ApplicationController
    include WarmEntry

    allow_unauthenticated_access only: :result
    before_action :private_link_response

    def show
      return redirect_to(account_security_path, status: :see_other) unless link_attempt&.waiting_for?(Current.session)

      @link_attempt = params[OidcLinkFlow::PARAM]
      render warm_entry? ? :show : "profiles/link_oidc_redirect"
    end

    def result
      attempt = OidcLinkAttempt.take_receipt(params[OidcLinkFlow::RESULT_PARAM])
      login = resume_session
      return redirect_to(sign_in_path, alert: signed_out_message(attempt)) unless login

      request.session_options[:skip] = true
      attempt.announce_to!(login) if attempt && (!attempt.linked? || attempt.started_by?(login))
      if (attempt.nil? ? params[OidcLinkFlow::ORIGIN_PARAM] != "classic" : attempt.warm?) && WebPreview::Access.current.allows?(Current.user)
        redirect_to web_preview_account_section_path(section: "security", anchor: "single-sign-on"), status: :see_other
      else
        redirect_to profile_path
      end
    end

    private

    def private_link_response
      response.headers["Cache-Control"] = "private, no-store"
      response.headers["Referrer-Policy"] = "strict-origin"
    end

    def link_attempt
      return @link_attempt_record if defined?(@link_attempt_record)

      @link_attempt_record = OidcLinkAttempt.by_token(params[OidcLinkFlow::PARAM])
    end

    def warm_entry_page?
      (link_attempt.nil? || link_attempt.warm?) && WebPreview::Access.current.allows?(Current.user)
    end

    def account_security_path
      return profile_path unless warm_entry_page?

      web_preview_account_section_path(section: "security", anchor: "single-sign-on")
    end

    def signed_out_message(attempt)
      OidcLinkFlow.message_for(attempt, SettingsService.get(:oidc_provider_name, default: "SSO")).last if attempt && !attempt.linked?
    end

    def sign_in_path
      SettingsService.oidc_auto_redirect? ? new_session_path(local: 1) : new_session_path
    end
  end
end
