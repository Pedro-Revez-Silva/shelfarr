# frozen_string_literal: true

module OfflineContinuity
  PREFIX = "shelfarr_offline_"
  LIFETIME = 400.days
  OFFLINE_WINDOW_LIMIT = 30.days

  def self.cookie_name(mount)
    "#{PREFIX}#{Digest::SHA256.hexdigest(mount).first(16)}"
  end

  private

  def rotate_offline_continuity(include_reader: false)
    write_offline_marker(consumer_library_path, read_offline_continuity_cookie) if include_reader
    write_offline_marker(web_preview_path, offline_continuity_cookie)
  end

  def offline_continuity
    cookies[offline_continuity_cookie].presence
  end

  def offline_continuity_cookie
    OfflineContinuity.cookie_name(web_preview_path)
  end

  def read_offline_continuity_cookie
    OfflineContinuity.cookie_name(consumer_library_path)
  end

  def confirm_read_offline_continuity
    primary = read_offline_continuity_cookie
    initial = "#{primary}_initial"
    cookies[primary].presence || cookies[initial].presence || write_offline_marker(consumer_library_path, initial)
  end

  def write_offline_marker(path, name)
    value = SecureRandom.alphanumeric(24)
    cookies[name] = { value: value, path: path, expires: LIFETIME.from_now,
      same_site: :lax, secure: request.ssl?, httponly: false }
    value
  end

  def offline_window
    now = Time.current
    ends = [ Current.session.created_at + SettingsService.get(:session_max_age_days, default: 30).to_i.days, now + OFFLINE_WINDOW_LIMIT ]
    cookie_expiry = signed_cookie_expiry
    ends << cookie_expiry if cookie_expiry
    (ends.min - now).clamp(0, OFFLINE_WINDOW_LIMIT.to_i).to_i
  end

  def signed_cookie_expiry
    envelope = JSON.parse(Base64.strict_decode64(cookies[:session_id].to_s.split("--").first.to_s))
    expiry = envelope.is_a?(Hash) ? envelope.dig("_rails", "exp") : nil
    expiry.nil? ? nil : Time.iso8601(expiry)
  rescue ArgumentError, JSON::ParserError, TypeError
    Time.current
  end
end
