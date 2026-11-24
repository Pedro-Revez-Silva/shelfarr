# frozen_string_literal: true

class OidcLinkFlow
  PARAM = "oidc_link"
  SIGN_IN_PARAM = "oidc_sign_in"
  FAILURE_PARAM = "oidc_link_failure"
  HINT_KEY = "oidc_link_state"
  OUTCOME_KEY = "oidc_link_outcome"
  LEGACY_KEY = "pending_oidc_link_user_id"
  LEGACY_REFUSAL = 0
  ATTEMPT_ENV = "shelfarr.oidc_link_attempt"
  STALE_RETURN = "csrf_detected"
  STALE_LINK = "stale_link"
  REASON = /\A[a-z_]{1,64}\z/
  OUTCOME_TTL = 10.minutes
  MESSAGE_LIMIT = 300

  StaleRequest = Class.new(StandardError)

  Verdict = Data.define(:status, :warm, :reason, :attempt) do
    def linkable?
      status == :linkable
    end
  end

  def self.guard_request(env)
    query = Rack::Request.new(env).GET
    claimed = query[PARAM]
    if claimed.nil?
      return if query[SIGN_IN_PARAM] == "1" || !env["rack.session"].key?(LEGACY_KEY)

      raise StaleRequest, STALE_LINK
    end

    attempt = OidcLinkAttempt.by_token(claimed)
    login = Session.find_by(id: ActionDispatch::Request.new(env).cookie_jar.signed[:session_id])
    raise StaleRequest, STALE_LINK unless attempt&.waiting_for?(login)

    env[ATTEMPT_ENV] = attempt
  end

  def self.provider_state(env)
    state = SecureRandom.hex(16)
    attempt = env[ATTEMPT_ENV]
    if attempt && !attempt.leave_for_provider!(state)
      ActionDispatch::Request.new(env).session_options[:skip] = true
      raise StaleRequest, STALE_LINK
    end
    new(env["rack.session"]).mark_provider_request(linking: attempt.present?, state: state)
    state
  end

  def self.protect_callback(env)
    current = env["rack.session"]["omniauth.state"]
    returned = Rack::Request.new(env).GET["state"]
    return if current.blank? || (returned.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(current.to_s, returned))

    raise StaleRequest, STALE_RETURN
  end

  def self.failure_response(env)
    status, headers, body = OmniAuth::FailureEndpoint.new(env).redirect_to_failure
    headers["Location"] = marked_failure_location(headers["Location"], env)
    [ status, headers, body ]
  end

  def self.marked_failure_location(location, env)
    marker = note_failure(env)
    marker ? "#{location}&#{FAILURE_PARAM}=#{marker}" : location
  rescue ActiveRecord::ActiveRecordError => error
    Rails.logger.error("[OIDC] Could not record a link failure: #{error.class}")
    location
  end

  def self.note_failure(env)
    request = Rack::Request.new(env)
    state = request.GET["state"]
    attempt = state ? OidcLinkAttempt.by_state(state) : OidcLinkAttempt.by_token(request.GET[PARAM])
    return unless attempt

    reason = env["omniauth.error.type"].to_s
    reason = "unknown_error" unless reason.match?(REASON)
    reason = STALE_LINK unless state.nil? || attempt.fail!(reason)
    marker = SecureRandom.urlsafe_base64(24)
    marker if attempt.mark_failure!(marker, reason)
  end

  def initialize(session)
    @session = session
  end

  def start(user:, login:, warm:)
    OidcLinkAttempt.start!(user: user, login: login, warm: warm)
  end

  def mark_provider_request(linking:, state:)
    if linking
      @session[HINT_KEY] = OidcLinkAttempt.digest(state)
      @session[LEGACY_KEY] = LEGACY_REFUSAL
    else
      @session.delete(HINT_KEY)
      @session.delete(LEGACY_KEY)
    end
  end

  def land(state)
    digest = OidcLinkAttempt.digest(state) if state.is_a?(String)
    hinted = digest.present? && ActiveSupport::SecurityUtils.secure_compare(@session[HINT_KEY].to_s, digest)
    attempt = OidcLinkAttempt.by_state(state)
    legacy = @session.delete(LEGACY_KEY)
    return unless hinted || attempt || legacy

    @session.delete(HINT_KEY) if hinted
    login = yield
    return Verdict.new(status: login ? :expired : :signed_out, warm: false, reason: nil, attempt: nil) unless attempt

    status = judge(attempt, login)
    attempt.refuse!(status.to_s) unless status == :linkable
    Verdict.new(status: status, warm: attempt.warm?, reason: nil, attempt: attempt)
  end

  def take_failure(marker)
    return unless marker.is_a?(String)

    attempt = OidcLinkAttempt.find_by(failure_digest: OidcLinkAttempt.digest(marker))
    return unless attempt

    attempt.update_columns(failure_digest: nil)
    return unless attempt.started_by?(yield)

    Verdict.new(status: :failed, warm: attempt.warm?, reason: attempt.reason, attempt: attempt)
  end

  def unlink!(user)
    user.with_lock do
      OidcLinkAttempt.void_pending_for!(user)
      user.unlink_oidc_identity!
    end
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

  def judge(attempt, login)
    return :signed_out unless login
    return :other_sign_in unless attempt.started_by?(login)
    return :expired unless attempt.status == "in_flight"
    return :expired if attempt.expired?
    return :provider_changed unless SettingsService.oidc_configured? && attempt.provider_fingerprint == OidcLinkAttempt.provider_fingerprint

    :linkable
  end
end
