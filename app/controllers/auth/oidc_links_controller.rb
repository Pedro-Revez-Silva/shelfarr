# frozen_string_literal: true

module Auth
  class OidcLinksController < ApplicationController
    include WarmEntry

    def show
      response.headers["Cache-Control"] = "private, no-store"
      response.headers["Referrer-Policy"] = "strict-origin"
      return redirect_to(account_security_path, status: :see_other) unless link_attempt&.waiting_for?(Current.session)

      @link_attempt = params[OidcLinkFlow::PARAM]
      render warm_entry? ? :show : "profiles/link_oidc_redirect"
    end

    private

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
  end
end
