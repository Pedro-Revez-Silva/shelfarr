# frozen_string_literal: true

class AgentSecretHandoff < ApplicationRecord
  TTL = 15.minutes
  PUBLIC_ID_PREFIX = "shh_"
  PUBLIC_ID_FORMAT = /\Ashh_[1-9A-HJ-NP-Za-km-z]{24}\z/
  TARGET_KINDS = %w[setting download_client].freeze
  STATUSES = %w[pending fulfilled cancelled].freeze
  DOWNLOAD_CLIENT_FIELDS = %w[password api_key].freeze
  MAX_SECRET_LENGTH = 10_000
  MAX_LABEL_LENGTH = 120
  MAX_HINT_LENGTH = 500

  class Unavailable < StandardError; end
  class Rejected < StandardError; end

  belongs_to :user
  belongs_to :api_token, optional: true

  before_validation :assign_defaults, on: :create

  validates :public_id, presence: true, uniqueness: true
  validates :target_kind, inclusion: { in: TARGET_KINDS }
  validates :status, inclusion: { in: STATUSES }
  validates :label, presence: true, length: { maximum: MAX_LABEL_LENGTH }
  validates :hint, length: { maximum: MAX_HINT_LENGTH }
  validates :expires_at, presence: true
  validate :target_accepts_secret, on: :create

  scope :pending, -> { where(status: "pending") }
  scope :awaiting, -> { pending.where("expires_at > ?", Time.current) }

  class << self
    def target_error(kind, key, record_id = nil)
      case kind.to_s
      when "setting" then setting_target_error(key.to_s)
      when "download_client" then download_client_target_error(key.to_s, record_id)
      else "target_kind must be one of: #{TARGET_KINDS.join(', ')}"
      end
    end

    def find_awaiting(public_id)
      return nil unless public_id.is_a?(String) && public_id.match?(PUBLIC_ID_FORMAT)

      awaiting.find_by(public_id: public_id)
    end

    private

    def setting_target_error(key)
      return "Unknown setting: #{key}" unless SettingsService::DEFINITIONS.key?(key.to_sym)
      return "#{key} is not a secret setting. Set it with apply_settings instead." unless SettingsService.secret_setting_key?(key)
      return "#{key} is managed by #{SettingsService.env_override_name(key)} and cannot be changed from Shelfarr." if SettingsService.env_managed?(key)

      nil
    end

    def download_client_target_error(key, record_id)
      return "target_key must be one of: #{DOWNLOAD_CLIENT_FIELDS.join(', ')}" unless DOWNLOAD_CLIENT_FIELDS.include?(key)
      return "target_record_id must name an existing download client" unless record_id.present? && DownloadClient.exists?(id: record_id)

      nil
    end
  end

  def open?
    status == "pending" && expires_at.present? && expires_at > Time.current
  end

  def effective_status
    return "expired" if status == "pending" && !open?

    status
  end

  def configured?
    case target_kind
    when "setting" then SettingsService.configured?(target_key)
    when "download_client" then DownloadClient.find_by(id: target_record_id)&.public_send(target_key).present? || false
    else false
    end
  end

  def target_name
    return SettingsService.label_for(target_key) if target_kind == "setting"

    client = DownloadClient.find_by(id: target_record_id)
    "#{client&.name || 'Download client'} #{target_key == 'api_key' ? 'API key' : 'password'}"
  end

  def fulfill!(secret_value, actor:)
    value = prepared(secret_value)
    with_lock do
      raise Unavailable, "This request is no longer waiting for a secret." unless open?

      write_secret!(value)
      update!(status: "fulfilled", fulfilled_at: Time.current)
    end
    ActivityLog.track(action: "agent.secret_fulfilled", user: actor, details: { handoff_id: public_id, target_kind: target_kind, target_key: target_key, target_record_id: target_record_id }.compact)
    self
  end

  def cancel!
    with_lock { update!(status: "cancelled") if status == "pending" }
    self
  end

  private

  def assign_defaults
    self.public_id ||= "#{PUBLIC_ID_PREFIX}#{SecureRandom.base58(24)}"
    self.status ||= "pending"
    self.expires_at ||= TTL.from_now
  end

  def target_accepts_secret
    error = self.class.target_error(target_kind, target_key, target_record_id)
    errors.add(:base, error) if error
  end

  def prepared(secret_value)
    value = secret_value.is_a?(String) ? secret_value : ""
    value = value.strip unless target_key.to_s.include?("password")
    raise Rejected, "Enter the secret before saving it." if value.empty?
    raise Rejected, "The secret is too long." if value.length > MAX_SECRET_LENGTH

    value
  end

  def write_secret!(value)
    error = self.class.target_error(target_kind, target_key, target_record_id)
    raise Rejected, error if error

    target_kind == "setting" ? write_setting!(value) : write_download_client!(value)
  end

  def write_setting!(value)
    result = ServerSettings::Change.new(lookup: ->(key) { key.to_s == target_key ? value : SettingsService.get(key) }).apply([ [ target_key, value ] ])
    raise Rejected, result.rejections.map(&:text).to_sentence if result.rejected?
  end

  def write_download_client!(value)
    client = DownloadClient.find(target_record_id)
    result = DownloadClientAdministration.update(client, target_key.to_sym => value)
    raise Rejected, client.errors.full_messages.to_sentence unless result.saved?
  end
end
