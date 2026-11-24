# frozen_string_literal: true

module Auth
  class OidcLinksController < ApplicationController
    include WarmEntry

    def show
      response.headers["Cache-Control"] = "private, no-store"
      response.headers["Referrer-Policy"] = "strict-origin"
      return redirect_to(account_security_path, status: :see_other) unless link_attempts.waiting?(link_attempt, Current.session)

      @link_attempt = link_attempt
      render warm_entry? ? :show : "profiles/link_oidc_redirect"
    end

    private

    def link_attempts
      @link_attempts ||= OidcLinkAttempt.new(session)
    end

    def link_attempt
      OidcLinkAttempt.identifier(params[OidcLinkAttempt::PARAM])
    end

    def warm_entry_page?
      OidcLinkAttempt.warm?(link_attempt) && WebPreview::Access.current.allows?(Current.user)
    end

    def account_security_path
      return profile_path unless warm_entry_page?

      web_preview_account_section_path(section: "security", anchor: "single-sign-on")
    end
  end
end
