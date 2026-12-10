# frozen_string_literal: true

module WebPreview
  class Access
    VARIABLE = "SHELFARR_WEB_PREVIEW_USER_IDS"
    MAX_USERS = 100
    USER_ID = /\A[1-9]\d{0,18}\z/

    @memo = [ :unset, nil ]

    class << self
      def current
        raw = ENV[VARIABLE]
        raw = "all" if raw.nil? && Rails.env.production?
        return @memo.last if @memo.first == raw

        access = new(raw)
        @memo = [ raw&.dup, access ]
        access
      end
    end

    attr_reader :user_ids

    def initialize(raw)
      @all_users = raw == "all"
      @user_ids = @all_users ? [].freeze : parse(raw)
    end

    def configured?
      @all_users || user_ids.any?
    end

    def everyone?
      @all_users
    end

    def allows?(user)
      user.present? && (@all_users || user_ids.include?(user.id))
    end

    private

    def parse(raw)
      return [] if raw.blank?

      entries = raw.split(",", -1).map(&:strip)
      valid = entries.size <= MAX_USERS && entries.all? { |entry| entry.match?(USER_ID) }
      unless valid
        Rails.logger.error("#{VARIABLE} is malformed (expected all or up to #{MAX_USERS} comma-separated user ids); the web preview stays off for everyone")
        return []
      end

      entries.map(&:to_i).uniq.freeze
    end
  end
end
