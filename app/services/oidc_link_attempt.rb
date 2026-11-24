# frozen_string_literal: true

class OidcLinkAttempt
  ATTEMPT_KEY = "oidc_link_attempt"
  FLIGHT_KEY = "oidc_link_flight"
  FAILURE_KEY = "oidc_link_failure"
  OUTCOME_KEY = "oidc_link_outcome"
  LEGACY_KEY = "pending_oidc_link_user_id"
  PARAM = "oidc_link"
  FAILURE_PARAM = "oidc_link_failure"
  STALE_RETURN = "csrf_detected"
  WARM_ORIGIN = "warm"
  CLASSIC_ORIGIN = "classic"
  ID = /\A(?:warm|classic)-[A-Za-z0-9_-]{43}\z/
  REASON = /\A[a-z_]{1,64}\z/
  TTL = 10.minutes
  OUTCOME_TTL = 10.minutes
  MESSAGE_LIMIT = 300

  StaleReturn = Class.new(StandardError)

  Verdict = Data.define(:status, :warm, :reason) do
    def linkable?
      status == :linkable
    end
  end

  def self.identifier(value)
    value if value.is_a?(String) && value.match?(ID)
  end

  def self.warm?(id)
    id.to_s.start_with?("#{WARM_ORIGIN}-")
  end

  def self.provider_fingerprint
    values = %i[oidc_issuer oidc_client_id oidc_client_secret oidc_scopes].map { |key| SettingsService.get(key).to_s.strip }
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, values.join("\n"))
  end

  def self.provider_state(env)
    state = SecureRandom.hex(16)
    new(env["rack.session"]).leave_for_provider(Rack::Request.new(env).GET[PARAM], state)
    state
  end

  def self.protect_flight(env)
    new(env["rack.session"]).protect_flight(Rack::Request.new(env).GET["state"])
  end

  def self.failure_response(env)
    request = Rack::Request.new(env)
    marker = new(env["rack.session"]).note_failure(state: request.GET["state"], claimed: request.GET[PARAM], reason: env["omniauth.error.type"])
    status, headers, body = OmniAuth::FailureEndpoint.new(env).redirect_to_failure
    headers["Location"] = "#{headers["Location"]}&#{FAILURE_PARAM}=#{marker}" if marker
    [ status, headers, body ]
  end

  def initialize(session)
    @session = session
  end

  def start(user:, login:, warm:)
    void_flight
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

  def waiting?(claimed, login)
    stored = @session[ATTEMPT_KEY]
    stored.is_a?(Hash) && started_by?(stored, login) && claims?(stored, claimed) && !expired?(stored)
  end

  def leave_for_provider(claimed, state)
    legacy = @session.delete(LEGACY_KEY)
    return @session.delete(FLIGHT_KEY) if claimed.nil? && legacy.nil?

    stored = @session[ATTEMPT_KEY]
    flight = if stored.is_a?(Hash) && claims?(stored, claimed)
      @session.delete(ATTEMPT_KEY)
      stored
    else
      { "id" => self.class.identifier(claimed), "void" => true }
    end
    @session[FLIGHT_KEY] = flight.merge("state" => digest(state))
  end

  def protect_flight(state)
    flight = @session[FLIGHT_KEY]
    raise StaleReturn, STALE_RETURN if flight.is_a?(Hash) && !same_state?(flight, state)
  end

  def land(state)
    flight = @session[FLIGHT_KEY]
    if same_state?(flight, state)
      @session.delete(FLIGHT_KEY)
      return verdict(flight, yield)
    end
    return unless @session.delete(LEGACY_KEY)

    Verdict.new(status: yield ? :expired : :signed_out, warm: false, reason: nil)
  end

  def note_failure(state:, claimed:, reason:)
    failed = if same_state?(@session[FLIGHT_KEY], state)
      @session.delete(FLIGHT_KEY)
    elsif state.nil? && @session[ATTEMPT_KEY].is_a?(Hash) && claims?(@session[ATTEMPT_KEY], claimed)
      @session.delete(ATTEMPT_KEY)
    end
    return unless failed

    marker = SecureRandom.urlsafe_base64(24)
    @session[FAILURE_KEY] = failed.merge("marker" => digest(marker), "reason" => reason.to_s.match?(REASON) ? reason.to_s : "unknown_error")
    marker
  end

  def take_failure(marker)
    failed = @session[FAILURE_KEY]
    return unless failed.is_a?(Hash) && marker.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(failed["marker"].to_s, digest(marker))

    @session.delete(FAILURE_KEY)
    return unless started_by?(failed, yield)

    Verdict.new(status: :failed, warm: self.class.warm?(failed["id"]), reason: failed["reason"])
  end

  def forget
    @session.delete(ATTEMPT_KEY)
    void_flight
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

  def void_flight
    @session[FLIGHT_KEY] = @session[FLIGHT_KEY].merge("void" => true) if @session[FLIGHT_KEY].is_a?(Hash)
  end

  def digest(state)
    Digest::SHA256.hexdigest(state.to_s)
  end

  def same_state?(flight, state)
    flight.is_a?(Hash) && state.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(flight["state"].to_s, digest(state))
  end

  def claims?(stored, claimed)
    claimed.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(stored["id"].to_s, claimed)
  end

  def started_by?(stored, login)
    login.present? && stored["session_id"] == login.id && stored["user_id"] == login.user_id
  end

  def expired?(stored)
    stored["expires_at"].to_i < Time.current.to_i
  end

  def verdict(flight, login)
    Verdict.new(status: judge(flight, login), warm: self.class.warm?(flight["id"]), reason: nil)
  end

  def judge(flight, login)
    return :signed_out unless login
    return :expired if flight["void"]
    return :other_sign_in unless started_by?(flight, login)
    return :expired if expired?(flight)
    return :provider_changed unless SettingsService.oidc_configured? && flight["provider"] == self.class.provider_fingerprint

    :linkable
  end
end
