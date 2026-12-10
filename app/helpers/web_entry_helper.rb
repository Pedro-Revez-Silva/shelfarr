module WebEntryHelper
  FALLBACK_PAGES = %w[sign_in verify sign_up connect connected sso_sign_in sso_link].freeze

  def entry_post(action, method: "post")
    token = form_authenticity_token(form_options: { action: action, method: method }) if protect_against_forgery?
    { action: action, token: token }
  end

  def entry_messages
    flash.filter_map do |kind, message|
      next if message.blank?

      { kind: kind, message: message.to_s }
    end.sort_by { |message| message[:kind] == "alert" ? 0 : 1 }
  end

  def entry_provider
    SettingsService.get(:oidc_provider_name, default: "SSO")
  end
end
