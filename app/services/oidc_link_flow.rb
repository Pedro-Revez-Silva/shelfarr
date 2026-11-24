# frozen_string_literal: true

class OidcLinkFlow
  PARAM = "oidc_link"
  SIGN_IN_PARAM = "oidc_sign_in"
  RESULT_PARAM = "oidc_link_result"
  LINK_PATH = "/auth/oidc/link"
  SIGN_IN_PATH = "/auth/oidc"
  SIGN_IN_HINT_KEY = "oidc_sign_in_state"
  OUTCOME_KEY = "oidc_link_outcome"
  LEGACY_KEY = "pending_oidc_link_user_id"
  ATTEMPT_ENV = "shelfarr.oidc_link_attempt"
  STALE_RETURN = "csrf_detected"
  STALE_LINK = OidcLinkAttempt::STALE
  REASON = /\A[a-z_]{1,64}\z/
  OUTCOME_TTL = 10.minutes
  MESSAGE_LIMIT = 300
  REFUSALS = {
    "signed_out" => "%{provider} was not linked because you are no longer signed in. Sign in and start linking again.",
    "other_sign_in" => "%{provider} was not linked because this browser is now signed in differently from when linking started. Nothing was changed.",
    "expired" => "That %{provider} link has expired or was already used. Nothing was changed; start linking again.",
    "provider_changed" => "Single sign-on settings changed while you were linking. Nothing was changed; start linking again.",
    "identity_taken" => "That OIDC account is already linked to another Shelfarr user.",
    "identity_conflict" => "This Shelfarr account is already linked to a different OIDC identity.",
    "no_identity" => "%{provider} did not send an identity. Nothing was changed."
  }.freeze

  StaleRequest = Class.new(StandardError)
  Result = Data.define(:outcome, :receipt)

  def self.request_path?(env)
    request = Rack::Request.new(env)
    [ SIGN_IN_PATH, LINK_PATH ].any? { |path| request.path.casecmp("#{request.script_name}#{path}").zero? }
  end

  def self.link_request?(env)
    request = Rack::Request.new(env)
    request.path.casecmp("#{request.script_name}#{LINK_PATH}").zero?
  end

  def self.keep_session_unwritten(env)
    ActionDispatch::Request.new(env).session_options[:skip] = true
  end

  def self.guard_request(env)
    query = Rack::Request.new(env).GET
    if link_request?(env)
      keep_session_unwritten(env)
      attempt = OidcLinkAttempt.by_token(query[PARAM])
      login = Session.find_by(id: ActionDispatch::Request.new(env).cookie_jar.signed[:session_id])
      raise StaleRequest, STALE_LINK unless attempt&.waiting_for?(login)

      env[ATTEMPT_ENV] = attempt
    elsif query.key?(PARAM) || (query[SIGN_IN_PARAM] != "1" && env["rack.session"].key?(LEGACY_KEY))
      keep_session_unwritten(env)
      raise StaleRequest, STALE_LINK
    end
  end

  def self.provider_state(env)
    state = SecureRandom.hex(16)
    session = env["rack.session"]
    attempt = env[ATTEMPT_ENV]
    if attempt
      raise StaleRequest, STALE_LINK unless attempt.leave_for_provider!(state: state, nonce: session["omniauth.nonce"])
    elsif session.key?(LEGACY_KEY)
      session[SIGN_IN_HINT_KEY] = OidcLinkAttempt.digest(state)
    end
    state
  end

  def self.route_callback(env)
    session = env["rack.session"]
    returned = Rack::Request.new(env).GET["state"]
    attempt = OidcLinkAttempt.by_state(returned)
    if attempt
      keep_session_unwritten(env)
      session["omniauth.state"] = returned
      session["omniauth.nonce"] = attempt.nonce
      env[ATTEMPT_ENV] = attempt
      return
    end

    current = session["omniauth.state"]
    return if current.blank? || (returned.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(current.to_s, returned))

    raise StaleRequest, STALE_RETURN
  end

  def self.failure_response(env)
    receipt = link_failure_receipt(env)
    return OmniAuth::FailureEndpoint.new(env).redirect_to_failure unless receipt

    location = "#{env["SCRIPT_NAME"]}#{LINK_PATH}/result?#{{ RESULT_PARAM => receipt }.to_query}"
    [ 302, { "Location" => location, "Cache-Control" => "private, no-store" }, [] ]
  rescue ActiveRecord::ActiveRecordError => error
    Rails.logger.error("[OIDC] Could not record a link failure: #{error.class}")
    OmniAuth::FailureEndpoint.new(env).redirect_to_failure
  end

  def self.link_failure_receipt(env)
    request = Rack::Request.new(env)
    state = request.GET["state"]
    keep_session_unwritten(env) if state || link_request?(env)
    attempt = state ? OidcLinkAttempt.by_state(state) : (OidcLinkAttempt.by_token(request.GET[PARAM]) if link_request?(env))
    return unless attempt

    keep_session_unwritten(env)
    reason = env["omniauth.error.type"].to_s
    reason = "unknown_error" unless reason.match?(REASON)
    (state && attempt.conclude!(to: "failed", reason: reason)) || attempt.mark_stale!
  end

  def self.message_for(attempt, provider)
    return [ :alert, format(REFUSALS.fetch("expired"), provider: provider) ] if attempt.reason == STALE_LINK
    return [ :notice, "#{provider} is now linked to your account." ] if attempt.status == "linked"
    return [ :alert, "Linking #{provider} was cancelled. Nothing was changed." ] if attempt.reason == "access_denied"
    return [ :alert, format(REFUSALS.fetch(attempt.reason), provider: provider) ] if REFUSALS.key?(attempt.reason)

    [ :alert, "#{provider} did not link your account (#{attempt.reason}). Nothing was changed." ]
  end

  def initialize(session)
    @session = session
  end

  def start(user:, login:, warm:)
    OidcLinkAttempt.start!(user: user, login: login, warm: warm)
  end

  def complete(attempt, auth_hash)
    login = yield
    refusal = judge(attempt, login)
    refusal ||= "no_identity" unless auth_hash
    return Result.new(outcome: :refused, receipt: attempt.conclude!(to: "refused", reason: refusal) || attempt.mark_stale!) if refusal

    completion = attempt.claim_and_link!(login.user, provider: auth_hash["provider"], uid: auth_hash["uid"])
    Result.new(outcome: completion.outcome, receipt: completion.receipt || attempt.mark_stale!)
  end

  def legacy_return?(state)
    return false unless @session.key?(LEGACY_KEY)

    hint = @session[SIGN_IN_HINT_KEY]
    if state.is_a?(String) && hint.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(hint, OidcLinkAttempt.digest(state))
      @session.delete(SIGN_IN_HINT_KEY)
      return false
    end
    true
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
    return "signed_out" unless login
    return "other_sign_in" unless attempt.started_by?(login)
    return "expired" unless attempt.status == "in_flight" && !attempt.expired?

    "provider_changed" unless SettingsService.oidc_configured? && attempt.provider_fingerprint == OidcLinkAttempt.provider_fingerprint
  end
end
