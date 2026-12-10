# frozen_string_literal: true

class WebPreview::BootstrapController < WebPreview::APIController
  CSRF_LIFETIME = 2.hours
  SIGN_IN = { available: false, reason: "rails_sign_in" }.freeze

  def show
    render json: { authenticated: true, account: web_preview_account_id, csrf_token: form_authenticity_token,
      expires_in: CSRF_LIFETIME.to_i, offline_expires_in: offline_window, offline_continuity: offline_continuity }.compact
  end

  private

  def web_preview_verify_account
  end

  def web_preview_signed_out
    private_response
    render json: { authenticated: false, csrf_token: form_authenticity_token, expires_in: CSRF_LIFETIME.to_i, sign_in: SIGN_IN }
  end
end
