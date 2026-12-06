# frozen_string_literal: true

module Kobo
  #
  class ProgressBridge
    CHOICE_STATUSES = %w[superseded needs_choice unknown_time clock_ahead].freeze
    STATUSES = (%w[shared echo no_place unsupported edition_changed unavailable] + CHOICE_STATUSES).freeze
    MAX_SOURCE_BYTES = 2048
    MUTATION_HISTORY = 8
    EARLIEST = Time.utc(2000, 1, 1)
    class NothingToChoose < StandardError; end

    class << self
      def activity_time(value)
        match = Consumer::ProgressWriter::TIMESTAMP.match(value) if value.is_a?(String)
        return unless match && Date.valid_date?(*match.captures.map(&:to_i))

        time = Time.iso8601(value).utc.floor(3)
        time.iso8601(3) if time >= EARLIEST
      end

      def written_by?(delivery, progress)
        return false unless progress&.locator.is_a?(Hash)

        observed = progress.observed_at&.utc&.iso8601(3)
        progress.client_mutation_id == mutation_for(delivery, progress.asset_id, observed, progress.locator) ||
          Array(delivery.progress_bridge&.fetch("mutations", nil)).include?(progress.client_mutation_id)
      end

      def mutation_for(delivery, asset_id, observed_at, locator)
        digest = Digest::SHA256.hexdigest([ "kobo-progress-v1", delivery.entitlement_id, delivery.revision_id,
          asset_id, observed_at, locator.to_json ].join("\0"))
        hex = digest[0, 32]
        hex[12] = "8"
        hex[16] = ((hex[16].to_i(16) & 0x3) | 0x8).to_s(16)
        [ hex[0, 8], hex[8, 4], hex[12, 4], hex[16, 4], hex[20, 12] ].join("-")
      end
    end

    def initialize(delivery)
      @delivery = delivery
      @device = delivery.kobo_device
      @user = @device.user
      @book = delivery.book
    end

    def call(bookmark)
      echo = OutboundProgress.received!(@delivery, bookmark)
      return unless @device.share_progress?
      return save(place(bookmark).except("source", "chapter_percent").merge("status" => "echo")) if echo

      save(evaluate(bookmark))
    rescue StandardError => error
      Rails.logger.warn("[Kobo] Reading place not shared (#{error.class.name})")
      save("status" => "unavailable")
    end

    def choose!
      bridge = @delivery.progress_bridge || {}
      raise NothingToChoose unless CHOICE_STATUSES.include?(bridge["status"]) && bridge["locator"]
      raise Consumer::ProgressWriter::Invalid, "This book is no longer in the library" unless @book&.ebook? && @book.acquired?

      current = @user.consumer_progresses.find_by(book: @book)
      mutation = SecureRandom.uuid
      Consumer::ProgressWriter.new(user: @user, book: @book).call(
        "asset_id" => bridge["asset_id"], "locator" => bridge["locator"], "expected_version" => current&.version || 0,
        "client_mutation_id" => mutation, "observed_at" => Time.current.utc.iso8601(3), "resolve_conflict" => true)
      save(bridge.merge("status" => "shared", "reason" => "chosen", "mutation_id" => mutation))
    end

    private

    def evaluate(bookmark)
      return { "status" => "no_place" } unless bookmark.is_a?(Hash)
      return place(bookmark).except("source", "chapter_percent").merge("status" => "unsupported", "reason" => "private_edition") if @delivery.private_source?

      place = place(bookmark)
      return place unless place["status"].nil?
      return place.merge("status" => "edition_changed") unless @book&.ebook? && @book.acquired?

      edition = edition()
      return place.merge(edition) unless edition["asset_id"]

      href = resolve(place.delete("source"), edition)
      return place.except("source").merge("status" => "unsupported", "reason" => "location_not_in_edition") unless href

      locations = { "progression" => place["chapter_percent"]&./(100.0), "totalProgression" => place["percent"]&./(100.0) }.compact
      candidate = place.merge("asset_id" => edition["asset_id"], "locator" => { "href" => href["href"], "type" => href["type"], "locations" => locations })
      return candidate.merge("status" => "needs_choice", "reason" => "edition_unverified") if @delivery.progress_generation_ambiguous?

      time = candidate["observed_at"] && Time.iso8601(candidate["observed_at"])
      return candidate.merge("status" => "unknown_time") unless time
      return candidate.merge("status" => "clock_ahead") if time > Time.current + Consumer::ProgressWriter::FUTURE_TOLERANCE

      write(candidate, time)
    end

    def place(bookmark)
      percent = percentage(bookmark["ProgressPercent"])
      chapter = percentage(bookmark["ContentSourceProgressPercent"])
      location = bookmark["Location"]
      source = location["Source"] if location.is_a?(Hash)
      type = location["Type"] if location.is_a?(Hash)
      summary = { "percent" => percent == :invalid ? nil : percent, "observed_at" => activity_time(bookmark["LastModified"]),
        "location_type" => type.is_a?(String) && type.match?(/\A[A-Za-z]{1,32}\z/) ? type : nil }.compact
      return summary.merge("status" => "unsupported", "reason" => "invalid_percent") if [ percent, chapter ].include?(:invalid)

      unless source.is_a?(String) && source.present?
        return summary.merge("status" => percent.to_f.positive? ? "unsupported" : "no_place", "reason" => percent.to_f.positive? ? "no_location" : nil).compact
      end
      return summary.merge("status" => "unsupported", "reason" => "location_not_in_edition") if source.bytesize > MAX_SOURCE_BYTES

      summary.merge("source" => source, "chapter_percent" => chapter).compact
    end

    def percentage(value)
      return nil if value.nil?
      return :invalid unless value.is_a?(Numeric) && value.finite? && value.between?(0, 100)

      value.to_f
    end

    def activity_time(value)
      self.class.activity_time(value)
    end

    def edition
      return { "status" => "edition_changed", "reason" => "not_downloaded" } if @delivery.last_download_at.nil?

      assets = Consumer::LibraryAssets.new(@book).list
      file = @delivery.open_source
      stat = file.stat
      matches = assets.select { |asset| asset.device == stat.dev && asset.inode == stat.ino && asset.size_bytes == stat.size }
      return { "status" => "edition_changed", "reason" => "not_a_current_asset" } unless matches.one?

      KoboPublication.new(@book).reading_order(file).merge("asset_id" => matches.first.id)
    rescue KoboPublication::Unavailable, Consumer::LibraryAssets::Unavailable
      { "status" => "edition_changed", "reason" => "file_changed" }
    ensure
      file&.close unless file&.closed?
    end

    def resolve(source, edition)
      path = URI::DEFAULT_PARSER.unescape(source.sub(/[?#].*\z/, ""))
      return unless path.valid_encoding? && !path.match?(/[\x00-\x1f\\]/)

      parts = path.split("!")
      path = parts.drop(1).reject(&:empty?).join("/") if parts.size > 1
      path = path.delete_prefix("/")
      items = edition.fetch("items")
      base = Pathname(edition.fetch("package_dir"))
      candidates = [ Pathname(path).cleanpath.to_s, base.join(path).cleanpath.to_s ].uniq.filter_map { |key| items[key] }.uniq
      candidates.sole if candidates.one?
    end

    def write(candidate, time, attempt: 1)
      progress = @user.consumer_progresses.find_by(book: @book)
      same_place = progress && progress.asset_id == candidate["asset_id"] && progress.locator == candidate["locator"]
      if progress
        return candidate.merge("status" => "needs_choice", "reason" => "saved_time_unknown") if progress.observed_at.nil? && !same_place
        return candidate.merge("status" => "superseded") if progress.observed_at && progress.observed_at > time
        return candidate.merge("status" => "needs_choice", "reason" => "same_time") if progress.observed_at == time && !same_place
        return candidate.merge("status" => "shared") if same_place && (progress.observed_at.nil? || progress.observed_at == time)
      end

      mutation = self.class.mutation_for(@delivery, candidate["asset_id"], candidate["observed_at"], candidate["locator"])
      Consumer::ProgressWriter.new(user: @user, book: @book).call(
        "asset_id" => candidate["asset_id"], "locator" => candidate["locator"], "expected_version" => progress&.version || 0,
        "client_mutation_id" => mutation, "observed_at" => candidate["observed_at"])
      candidate.merge("status" => "shared", "mutation_id" => mutation)
    rescue Consumer::ProgressWriter::Conflict
      attempt == 1 ? write(candidate, time, attempt: 2) : candidate.merge("status" => "needs_choice", "reason" => "concurrent")
    rescue Consumer::ProgressWriter::Invalid
      candidate.merge("status" => "edition_changed", "reason" => "not_a_current_asset")
    end

    def save(bridge)
      mutations = Array(@delivery.progress_bridge&.fetch("mutations", nil))
      mutations = (mutations - [ bridge["mutation_id"] ] + [ bridge["mutation_id"] ]).last(MUTATION_HISTORY) if bridge["mutation_id"]
      bridge = bridge.except("source", "mutation_id").merge("checked_at" => Time.current.utc.iso8601(3))
      bridge["mutations"] = mutations if mutations.any?
      @delivery.update_columns(progress_bridge: bridge)
      bridge
    end
  end
end
