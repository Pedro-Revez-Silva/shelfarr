# frozen_string_literal: true

class OidcLinkFlow
  PARAM = "oidc_link"
  SIGN_IN_PARAM = "oidc_sign_in"
  RESULT_PARAM = "oidc_link_result"
  ORIGIN_PARAM = "oidc_link_origin"
  LINK_PATH = "/auth/oidc/link"
  SIGN_IN_PATH = "/auth/oidc"
  SIGN_IN_COOKIE = "_shelfarr_oidc_sign_in"
  SIGN_IN_EPOCH_COOKIE = "#{SIGN_IN_COOKIE}_epoch"
  SIGN_IN_STATE_PREFIX = "sign_in."
  SIGN_IN_ENV = "shelfarr.oidc_sign_in"
  LEGACY_KEY = "pending_oidc_link_user_id"
  LEGACY_REFUSAL = 0
  ATTEMPT_ENV = "shelfarr.oidc_link_attempt"
  STALE_RETURN = "csrf_detected"
  STALE_LINK = OidcLinkAttempt::STALE
  REASON = /\A[a-z_]{1,64}\z/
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
    [ SIGN_IN_PATH, LINK_PATH ].any? { |path| on_path?(env, path) }
  end

  def self.link_request?(env)
    on_path?(env, LINK_PATH)
  end

  def self.on_path?(env, path)
    request = Rack::Request.new(env)
    request.path.downcase.delete_suffix("/").casecmp("#{request.script_name}#{path}").zero?
  end

  SIGN_IN_TTL = 10.minutes

  def self.sign_in_cookie_options(env)
    request = ActionDispatch::Request.new(env)
    { path: "#{request.script_name}#{OmniAuth.config.path_prefix}", httponly: true, same_site: :lax, secure: request.ssl? }
  end

  def self.sign_in_cookie_name(state)
    "#{SIGN_IN_COOKIE}_#{OidcLinkAttempt.digest(state).first(24)}"
  end

  def self.rotate_sign_in_epoch(env)
    jar = ActionDispatch::Request.new(env).cookie_jar
    epoch = SecureRandom.hex(16)
    jar.encrypted[SIGN_IN_EPOCH_COOKIE] = { value: epoch, **sign_in_cookie_options(env) }
    epoch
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
    else
      session[LEGACY_KEY] = LEGACY_REFUSAL if session.key?(LEGACY_KEY)
      state = "#{SIGN_IN_STATE_PREFIX}#{state}"
      jar = ActionDispatch::Request.new(env).cookie_jar
      epoch = jar.encrypted[SIGN_IN_EPOCH_COOKIE] || rotate_sign_in_epoch(env)
      pending = { "state" => OidcLinkAttempt.digest(state), "nonce" => session["omniauth.nonce"], "epoch" => epoch }
      jar.encrypted[sign_in_cookie_name(state)] = { value: pending, expires: SIGN_IN_TTL, **sign_in_cookie_options(env) }
    end
    state
  end

  def self.route_callback(env)
    session = env["rack.session"]
    request = Rack::Request.new(env)
    query = request.GET
    returned = query["state"]
    attempt = OidcLinkAttempt.by_state(returned)
    if attempt || query.key?(PARAM)
      keep_session_unwritten(env)
      raise StaleRequest, STALE_RETURN if attempt.nil? || !request.get? || request.params.key?("nonce")

      session["omniauth.state"] = returned
      session["omniauth.nonce"] = attempt.nonce
      env[ATTEMPT_ENV] = attempt
      return
    end

    jar = ActionDispatch::Request.new(env).cookie_jar
    pending = jar.encrypted[sign_in_cookie_name(returned)] if returned.is_a?(String)
    if pending.is_a?(Hash) && ActiveSupport::SecurityUtils.secure_compare(pending["state"].to_s, OidcLinkAttempt.digest(returned))
      jar.delete(sign_in_cookie_name(returned), **sign_in_cookie_options(env).slice(:path))
      raise StaleRequest, STALE_RETURN unless pending["epoch"].present? && pending["epoch"] == jar.encrypted[SIGN_IN_EPOCH_COOKIE]

      session["omniauth.state"] = returned
      session["omniauth.nonce"] = pending["nonce"]
      env[SIGN_IN_ENV] = true
      return
    end

    raise StaleRequest, STALE_RETURN if returned.is_a?(String) && returned.start_with?(SIGN_IN_STATE_PREFIX)

    current = session["omniauth.state"]
    return if current.blank? || (returned.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(current.to_s, returned))

    raise StaleRequest, STALE_RETURN
  end

  def self.failure_response(env)
    attempt, receipt = link_failure(env)
    return OmniAuth::FailureEndpoint.new(env).redirect_to_failure unless attempt

    location = "#{env["SCRIPT_NAME"]}#{LINK_PATH}/result?#{result_query(attempt, receipt).to_query}"
    [ 302, { "Location" => location, "Cache-Control" => "private, no-store" }, [] ]
  rescue ActiveRecord::ActiveRecordError => error
    Rails.logger.error("[OIDC] Could not record a link failure: #{error.class}")
    OmniAuth::FailureEndpoint.new(env).redirect_to_failure
  end

  def self.result_query(attempt, receipt)
    receipt ? { RESULT_PARAM => receipt } : { ORIGIN_PARAM => attempt.origin }
  end

  def self.link_failure(env)
    request = Rack::Request.new(env)
    state = request.GET["state"]
    keep_session_unwritten(env) if state || link_request?(env)
    attempt = state ? OidcLinkAttempt.by_state(state) : (OidcLinkAttempt.by_token(request.GET[PARAM]) if link_request?(env))
    return unless attempt

    keep_session_unwritten(env)
    reason = env["omniauth.error.type"].to_s
    reason = "unknown_error" unless reason.match?(REASON)
    [ attempt, (state && attempt.conclude!(to: "failed", reason: reason)) || attempt.mark_stale! ]
  end

  def self.take_outcome(login, provider, origins:)
    attempt = OidcLinkAttempt.take_outcome(login, origins: origins)
    return unless attempt

    tone, message = message_for(attempt, provider)
    { tone: tone == :notice ? "success" : "error", message: message }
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
    refusal ||= "no_identity" if auth_hash.nil? || auth_hash.dig("credentials", "id_token").blank?
    return Result.new(outcome: :refused, receipt: attempt.conclude!(to: "refused", reason: refusal) || attempt.mark_stale!) if refusal

    completion = attempt.claim_and_link!(login.user, provider: auth_hash["provider"], uid: auth_hash["uid"])
    Result.new(outcome: completion.outcome, receipt: completion.receipt || attempt.mark_stale!)
  end

  def legacy_return?(env)
    @session.key?(LEGACY_KEY) && !env[SIGN_IN_ENV]
  end

  def unlink!(user)
    user.with_lock do
      OidcLinkAttempt.void_pending_for!(user)
      user.unlink_oidc_identity!
    end
  end

  private

  def judge(attempt, login)
    return "signed_out" unless login
    return "other_sign_in" unless attempt.started_by?(login)
    return "expired" unless attempt.status == "in_flight" && !attempt.expired?

    "provider_changed" unless SettingsService.oidc_configured? && attempt.provider_fingerprint == OidcLinkAttempt.provider_fingerprint
  end
end
