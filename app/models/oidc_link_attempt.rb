# frozen_string_literal: true

class OidcLinkAttempt < ApplicationRecord
  TTL = 10.minutes
  RETENTION = 1.day
  ORIGINS = %w[warm classic].freeze
  STATUSES = %w[waiting in_flight claimed linked refused failed void].freeze
  PENDING = %w[waiting in_flight].freeze

  belongs_to :user

  validates :origin, inclusion: { in: ORIGINS }
  validates :status, inclusion: { in: STATUSES }

  def self.digest(value)
    Digest::SHA256.hexdigest(value.to_s)
  end

  def self.provider_fingerprint
    values = %i[oidc_issuer oidc_client_id oidc_client_secret oidc_scopes].map { |key| SettingsService.get(key).to_s.strip }
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, values.join("\n"))
  end

  def self.start!(user:, login:, warm:)
    token = SecureRandom.urlsafe_base64(32)
    transaction do
      where(expires_at: ...RETENTION.ago).delete_all
      where(user_id: user.id, status: PENDING).update_all(status: "void", updated_at: Time.current)
      create!(user: user, session_id: login.id, origin: warm ? "warm" : "classic", token_digest: digest(token),
        provider_fingerprint: provider_fingerprint, expires_at: TTL.from_now)
    end
    token
  end

  def self.void_pending_for!(user)
    where(user_id: user.id, status: PENDING).update_all(status: "void", updated_at: Time.current)
  end

  def self.by_token(token)
    find_by(token_digest: digest(token)) if token.is_a?(String)
  end

  def self.by_state(state)
    find_by(state_digest: digest(state)) if state.is_a?(String)
  end

  def warm?
    origin == "warm"
  end

  def expired?
    expires_at <= Time.current
  end

  def started_by?(login)
    login.present? && session_id == login.id && user_id == login.user_id
  end

  def waiting_for?(login)
    status == "waiting" && started_by?(login) && !expired?
  end

  def leave_for_provider!(state)
    move!(from: "waiting", to: "in_flight", state_digest: self.class.digest(state))
  end

  def refuse!(reason)
    move!(from: "in_flight", to: "refused", reason: reason)
  end

  def fail!(reason)
    move!(from: "in_flight", to: "failed", reason: reason)
  end

  def mark_failure!(marker, reason)
    self.class.where(id: id, failure_digest: nil).update_all(failure_digest: self.class.digest(marker), reason: reason, updated_at: Time.current) == 1
  end

  def claim_and_link!(user, provider:, uid:)
    self.class.transaction do
      if claim!
        link_claimed(user, provider: provider, uid: uid)
      else
        :used
      end
    end
  end

  private

  def claim!
    live = self.class.where(id: id, status: "in_flight", expires_at: Time.current..)
      .where(session_id: Session.where(user_id: user_id).select(:id))
    claimed = live.update_all(status: "claimed", updated_at: Time.current) == 1
    reload if claimed
    claimed
  end

  def move!(from:, to:, **changes)
    moved = self.class.where(id: id, status: from).update_all(status: to, updated_at: Time.current, **changes) == 1
    reload if moved
    moved
  end

  def link_claimed(user, provider:, uid:)
    user.lock!
    user.link_oidc_identity!(provider: provider, uid: uid)
    update_columns(status: "linked")
    :linked
  rescue User::OidcIdentityAlreadyLinkedError
    update_columns(status: "refused", reason: "identity_taken")
    :taken
  rescue User::OidcIdentityConflictError
    update_columns(status: "refused", reason: "identity_conflict")
    :conflict
  end
end
