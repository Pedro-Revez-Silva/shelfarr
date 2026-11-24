# frozen_string_literal: true

class OidcLinkAttempt
  ATTEMPT_KEY = :oidc_link_attempt
  OUTCOME_KEY = :oidc_link_outcome
  LEGACY_KEY = :pending_oidc_link_user_id
  PARAM = "oidc_link"
  WARM_ORIGIN = "warm"
  CLASSIC_ORIGIN = "classic"
  ID = /\A(?:warm|classic)-[A-Za-z0-9_-]{43}\z/
  TTL = 10.minutes
  OUTCOME_TTL = 10.minutes
  MESSAGE_LIMIT = 300

  Verdict = Data.define(:status, :warm) do
    def linkable?
      status == :linkable
    end

    def ours?
      %i[linkable expired provider_changed].include?(status)
    end
  end

  def self.identifier(value)
    value if value.is_a?(String) && value.match?(ID)
  end

  def self.warm?(id)
    id.to_s.start_with?("#{WARM_ORIGIN}-")
  end

  def self.provider_fingerprint
    Digest::SHA256.hexdigest([ SettingsService.get(:oidc_issuer), SettingsService.get(:oidc_client_id) ].map { |value| value.to_s.strip }.join("\n"))
  end

  def initialize(session)
    @session = session
  end

  def start(user:, login:, warm:)
    @session.delete(LEGACY_KEY)
    id = "#{warm ? WARM_ORIGIN : CLASSIC_ORIGIN}-#{SecureRandom.urlsafe_base64(32)}"
    @session[ATTEMPT_KEY] = {
      "id" => id,
      "user_id" => user.id,
      "session_id" => login.id,
      "provider" => self.class.provider_fingerprint,
      "expires_at" => TTL.from_now.to_i
    }
    id
  end

  def pending?
    @session.key?(ATTEMPT_KEY) || @session.key?(LEGACY_KEY)
  end

  def started_by?(login)
    stored = @session[ATTEMPT_KEY]
    login.present? && stored.is_a?(Hash) && stored["session_id"] == login.id && stored["user_id"] == login.user_id
  end

  def waiting?(claimed, login)
    stored = @session[ATTEMPT_KEY]
    started_by?(login) && claims?(stored, claimed) && stored["expires_at"].to_i >= Time.current.to_i
  end

  def take(claimed, login:)
    stored = @session.delete(ATTEMPT_KEY)
    legacy = @session.delete(LEGACY_KEY)
    stored = nil unless stored.is_a?(Hash)
    warm = self.class.warm?(self.class.identifier(claimed) || stored&.fetch("id", nil))
    Verdict.new(status: judge(stored, legacy, claimed, login), warm: warm)
  end

  def forget
    @session.delete(ATTEMPT_KEY)
    @session.delete(LEGACY_KEY)
  end

  def remember_outcome(user, tone, message)
    @session[OUTCOME_KEY] = { "user_id" => user.id, "tone" => tone, "message" => message.to_s.truncate(MESSAGE_LIMIT), "expires_at" => OUTCOME_TTL.from_now.to_i }
  end

  def take_outcome(user)
    outcome = @session.delete(OUTCOME_KEY)
    return unless outcome.is_a?(Hash) && outcome["user_id"] == user.id
    return if outcome["expires_at"].to_i < Time.current.to_i

    { tone: outcome["tone"].to_s, message: outcome["message"].to_s }
  end

  private

  def claims?(stored, claimed)
    claimed.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(stored["id"].to_s, claimed)
  end

  def judge(stored, legacy, claimed, login)
    return :signed_out unless login
    return legacy == login.user_id ? :linkable : :other_sign_in if stored.nil? && legacy && claimed.nil?
    return :expired unless stored
    return :other_sign_in unless stored["session_id"] == login.id && stored["user_id"] == login.user_id
    return :expired unless claimed.nil? || claims?(stored, claimed)
    return :expired if stored["expires_at"].to_i < Time.current.to_i
    return :provider_changed unless SettingsService.oidc_configured? && stored["provider"] == self.class.provider_fingerprint

    :linkable
  end
end
