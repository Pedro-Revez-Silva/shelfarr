# frozen_string_literal: true

module WebPreviewHardcoverAnswers
  extend ActiveSupport::Concern

  OFF = "Hardcover is switched off on this server."
  NEEDS_ACCESS = "Shelfarr needs a Hardcover token from an administrator, or your own connected Hardcover account, to read Hardcover."
  NOT_FOUND = "Hardcover could not find that page, or it is private."
  RATE_LIMITED = "Hardcover's rate limit was reached. Try again in a few minutes."
  REFUSED = "Hardcover rejected the credentials Shelfarr used. An administrator can check the Hardcover token, or you can reconnect your account in Account."
  UNREACHABLE = "Hardcover could not be reached right now. Try again shortly."

  included do
    before_action :require_hardcover
    rescue_from HardcoverClient::Error, with: :hardcover_unreachable
    rescue_from HardcoverClient::NotFoundError, with: -> { render_error("hardcover_not_found", :not_found, message: NOT_FOUND) }
    rescue_from HardcoverClient::RateLimitError, with: :hardcover_rate_limited
    rescue_from HardcoverClient::AuthenticationError, with: -> { render_error("hardcover_refused", :bad_gateway, message: REFUSED) }
    rescue_from Hardcover::Credentials::Unavailable, with: -> { render_error("hardcover_needs_access", :conflict, message: NEEDS_ACCESS) }
  end

  private

  def require_hardcover
    render_error("hardcover_off", :conflict, message: OFF) unless HardcoverIntegration.enabled?
  end

  def hardcover_rate_limited(error)
    retry_after = error.retry_after.to_i
    headers["Retry-After"] = retry_after.to_s if retry_after.positive?
    render_error("hardcover_rate_limited", :too_many_requests, message: RATE_LIMITED)
  end

  def hardcover_unreachable(error)
    Rails.logger.warn("[#{self.class.name}] Hardcover error: #{error.class}")
    render_error("hardcover_unreachable", :service_unavailable, message: UNREACHABLE)
  end
end
