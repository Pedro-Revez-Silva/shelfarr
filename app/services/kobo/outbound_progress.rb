# frozen_string_literal: true

module Kobo
  #
  #
  #
  class OutboundProgress
    MAX_PER_SYNC = 20
    SENT_HISTORY = 8
    SENDABLE = %w[queued sent].freeze
    class NothingToSend < StandardError; end

    class << self
      def refresh(device, only: nil, limit: MAX_PER_SYNC)
        return unless device.receive_progress?

        deliveries = only ? [ only ] : candidates(device).to_a
        deliveries = deliveries.select { |delivery| eligible?(delivery) }
        progresses = progresses_for(device, deliveries)
        pending = deliveries.select do |delivery|
          progress = progresses[delivery.book_id]
          progress && delivery.progress_outbound&.fetch("key", nil) != key(delivery, progress)
        end
        pending.first(limit).each { |delivery| new(delivery, progresses[delivery.book_id]).evaluate! }
      end

      def choose_for!(delivery)
        progress = progresses_for(delivery.kobo_device, [ delivery ])[delivery.book_id]
        raise NothingToSend unless new(delivery, progress).choose!
      end

      def progresses_for(device, deliveries)
        ids = deliveries.filter_map(&:book_id)
        return {} if ids.empty?

        device.user.consumer_progresses.where(book_id: ids).index_by(&:book_id)
      end

      def candidates(device)
        device.kobo_deliveries.where(kobo_account_book_id: nil).where.not(book_id: nil)
      end

      def eligible?(delivery)
        !delivery.private_source? && delivery.book_id.present?
      end

      def key(delivery, progress)
        [ progress.version, progress.client_mutation_id, delivery.revision_id, delivery.last_download_at.present?,
          delivery.progress_generation_ambiguous? ].join(":")
      end

      def serve(delivery, progress)
        outbound = delivery.progress_outbound
        stored = delivery.reading_state
        return [ stored, false ] unless outbound && SENDABLE.include?(outbound["status"]) && current?(delivery, progress, outbound)

        bookmark = stored&.dig("CurrentBookmark")
        chosen = outbound["reason"] == "chosen" && outbound.key?("chosen_kobo_bookmark") && bookmark == outbound["chosen_kobo_bookmark"]
        if kobo_reading?(delivery, bookmark) && !chosen
          kobo_time = ProgressBridge.activity_time(bookmark["LastModified"])
          return [ stored, false ] unless kobo_time && Time.iso8601(kobo_time) <= Time.iso8601(outbound.fetch("bookmark_at"))
        end
        [ state(delivery, stored, outbound), true ]
      rescue KoboPublication::Unavailable, Consumer::LibraryAssets::Unavailable
        [ stored, false ]
      end

      def kobo_reading?(delivery, bookmark)
        bookmark.is_a?(Hash) && !echo?(delivery, bookmark) &&
          (bookmark["Location"].is_a?(Hash) || (bookmark["ProgressPercent"].is_a?(Numeric) && bookmark["ProgressPercent"].positive?))
      end

      def current?(delivery, progress, outbound)
        delivery.kobo_device.receive_progress? && eligible?(delivery) && delivery.deliverable? && progress &&
          progress.user_id == delivery.kobo_device.user_id && progress.book_id == delivery.book_id &&
          progress.version == outbound["progress_version"] && progress.client_mutation_id == outbound["progress_mutation_id"] &&
          outbound["key"] == key(delivery, progress) && current_edition?(delivery, progress)
      end

      def current_edition?(delivery, progress)
        file = delivery.open_source
        stat = file.stat
        Consumer::LibraryAssets.new(delivery.book).list.any? do |asset|
          asset.id == progress.asset_id && asset.device == stat.dev && asset.inode == stat.ino && asset.size_bytes == stat.size
        end
      ensure
        file&.close unless file&.closed?
      end

      def sent!(deliveries)
        now = Time.current.utc.iso8601(3)
        deliveries.each do |delivery|
          outbound = delivery.progress_outbound
          next unless outbound && SENDABLE.include?(outbound["status"])

          entry = outbound.slice("source", "span", "package_dir")
          sent = ((outbound["sent"] || []).reject { |item| item.slice("source", "span") == entry.slice("source", "span") } + [ entry ]).last(SENT_HISTORY)
          delivery.update_columns(progress_outbound: outbound.merge("status" => "sent", "sent_at" => now, "sent" => sent))
        end
      end

      def received!(delivery, bookmark)
        echo = echo?(delivery, bookmark)
        outbound = delivery.progress_outbound
        if !echo && outbound && Array(outbound["sent"]).any? && kobo_reading?(delivery, bookmark)
          delivery.update_columns(progress_outbound: outbound.merge("sent" => []))
        end
        echo
      end

      def echo?(delivery, bookmark)
        location = bookmark["Location"] if bookmark.is_a?(Hash)
        return false unless location.is_a?(Hash) && location["Value"].is_a?(String) && location["Source"].is_a?(String)

        sent = delivery.progress_outbound&.fetch("sent", nil)
        return false unless sent.is_a?(Array)

        sent.any? { |entry| entry["span"] == location["Value"] && same_source?(location["Source"], entry) }
      end

      def same_source?(kobo_source, place)
        source = source_path(kobo_source.to_s)
        source.present? && (place["source"] == source || place["source"] == Pathname(place["package_dir"].to_s).join(source).cleanpath.to_s)
      end

      def source_path(source)
        path = URI::DEFAULT_PARSER.unescape(source.sub(/[?#].*\z/, ""))
        return unless path.valid_encoding? && !path.match?(/[\x00-\x1f\\]/) && path.bytesize <= ProgressBridge::MAX_SOURCE_BYTES

        parts = path.split("!")
        path = parts.drop(1).reject(&:empty?).join("/") if parts.size > 1
        Pathname(path.delete_prefix("/")).cleanpath.to_s
      end

      def state(delivery, stored, outbound)
        at = outbound.fetch("bookmark_at")
        stored ||= {}
        status = stored["StatusInfo"]
        status = { "LastModified" => at, "Status" => "Reading", "TimesStartedReading" => 1 } unless status.is_a?(Hash) && status["Status"].present? && status["Status"] != "ReadyToRead"
        bookmark = { "LastModified" => at, "Location" => { "Type" => "KoboSpan", "Source" => outbound.fetch("source"), "Value" => outbound.fetch("span") },
          "ContentSourceProgressPercent" => outbound.fetch("chapter_percent"), "ProgressPercent" => outbound["percent"] }.compact
        { "EntitlementId" => delivery.entitlement_id, "Created" => delivery.created_at.utc.iso8601(3),
          "LastModified" => at, "PriorityTimestamp" => at, "StatusInfo" => status,
          "Statistics" => stored["Statistics"].is_a?(Hash) ? stored["Statistics"] : { "LastModified" => at },
          "CurrentBookmark" => bookmark }
      end
    end

    def initialize(delivery, progress)
      @delivery = delivery
      @device = delivery.kobo_device
      @book = delivery.book
      @progress = progress
    end

    def evaluate!
      result = evaluate
      result["status"] == "queued" ? queue!(result) : record(result)
    rescue StandardError => error
      Rails.logger.warn("[Kobo] Shelfarr place not sent (#{error.class.name})")
      record(base.merge("status" => "unavailable"))
    end

    def choose!
      outbound = @delivery.progress_outbound || {}
      unless outbound["status"] == "needs_choice" && outbound["span"] && @progress &&
          outbound["key"] == self.class.key(@delivery, @progress) && @device.receive_progress? && self.class.eligible?(@delivery)
        raise NothingToSend
      end

      queue!(outbound.merge("status" => "queued", "reason" => "chosen", "bookmark_at" => Time.current.utc.iso8601(3),
        "chosen_kobo_bookmark" => @delivery.reading_state&.dig("CurrentBookmark")&.deep_dup)) || raise(NothingToSend)
    end

    private

    def base
      previous = @delivery.progress_outbound || {}
      { "key" => self.class.key(@delivery, @progress), "progress_version" => @progress.version,
        "progress_mutation_id" => @progress.client_mutation_id, "observed_at" => @progress.observed_at&.utc&.iso8601(3),
        "sent" => previous["sent"].is_a?(Array) ? previous["sent"] : [] }.compact
    end

    def evaluate
      result = base
      return result.merge("status" => "unsupported", "reason" => "not_an_ebook") unless @book&.ebook? && @progress.locator.is_a?(Hash)
      return result.merge("status" => "kobo_place") if ProgressBridge.written_by?(@delivery, @progress)
      return result.merge(plain_epub) unless @delivery.publication&.fetch("format", nil) == "KEPUB"
      return result.merge("status" => "waiting", "reason" => "not_downloaded") if @delivery.last_download_at.nil?

      place = destination
      return result.merge(place) if place["status"]

      candidate = result.merge(place)
      return candidate.merge("status" => "needs_choice", "reason" => "edition_unverified") if @delivery.progress_generation_ambiguous?
      return candidate.merge("status" => "needs_choice", "reason" => "unknown_time") unless candidate["observed_at"]

      compare(candidate)
    end

    def plain_epub
      reason = @delivery.publication["kepub_unavailable"]
      reason ? { "status" => "unsupported", "reason" => "kepub_unavailable", "kepub_reason" => reason } : { "status" => "unsupported", "reason" => "plain_epub" }
    end

    def destination
      file = @delivery.open_source
      stat = file.stat
      matches = Consumer::LibraryAssets.new(@book).list.select do |asset|
        asset.device == stat.dev && asset.inode == stat.ino && asset.size_bytes == stat.size
      end
      return { "status" => "unsupported", "reason" => "file_changed" } unless matches.one?
      return { "status" => "unsupported", "reason" => "different_edition" } unless matches.first.id == @progress.asset_id

      publication = KoboPublication.new(@book)
      order = publication.reading_order(file)
      path = chapter_path(@progress.locator["href"], order)
      return { "status" => "unsupported", "reason" => "location_not_in_edition" } unless path

      chapter = order.fetch("items").keys.index(path)
      original = publication.resource(file, path, limit: SpanIndex::MAX_BYTES)
      place =
        if @delivery.kepub_copy?
          delivered = @delivery.open_file
          copy = SpanIndex.new(publication.resource(delivered, path, limit: SpanIndex::MAX_BYTES))
          copy.locate(@progress.locator, spine_index: chapter, original: SpanIndex.new(original, require_spans: false))
        else
          SpanIndex.new(original).locate(@progress.locator, spine_index: chapter)
        end
      total = @progress.locator.dig("locations", "totalProgression")
      { "asset_id" => matches.first.id, "source" => path, "package_dir" => order.fetch("package_dir"), "span" => place.span,
        "method" => place.method, "chapter" => chapter + 1, "chapters" => order.fetch("items").size,
        "chapter_percent" => (place.fraction * 100).round,
        "percent" => total.is_a?(Numeric) && total.finite? && total.between?(0, 1) ? (total * 100).round : nil }.compact
    rescue SpanIndex::Unsupported => error
      { "status" => "unsupported", "reason" => error.reason }
    rescue KoboPublication::TooLarge
      { "status" => "unsupported", "reason" => "chapter_too_large" }
    rescue KoboPublication::Unavailable, Consumer::LibraryAssets::Unavailable
      { "status" => "unsupported", "reason" => "file_changed" }
    ensure
      file&.close unless file&.closed?
      delivered&.close unless delivered&.closed?
    end

    def chapter_path(href, order)
      return unless href.is_a?(String) && href.bytesize <= 2048

      path = URI::DEFAULT_PARSER.unescape(href.sub(/[?#].*\z/, ""))
      return unless path.valid_encoding? && !path.match?(/[\x00-\x1f\\]/)

      path = Pathname(path).cleanpath.to_s
      path if order.fetch("items").key?(path)
    end

    def compare(candidate)
      bookmark = @delivery.reading_state&.dig("CurrentBookmark")
      return queued(candidate) unless self.class.kobo_reading?(@delivery, bookmark)

      location = bookmark["Location"]
      if location.is_a?(Hash) && location["Value"] == candidate["span"] && self.class.same_source?(location["Source"], candidate)
        return candidate.merge("status" => "at_place")
      end

      kobo_time = ProgressBridge.activity_time(bookmark["LastModified"])
      return candidate.merge("status" => "needs_choice", "reason" => "kobo_time_unknown") unless kobo_time

      observed = Time.iso8601(candidate["observed_at"])
      kobo_time = Time.iso8601(kobo_time)
      return candidate.merge("status" => "needs_choice", "reason" => "kobo_newer", "kobo_at" => kobo_time.utc.iso8601(3)) if kobo_time > observed
      return candidate.merge("status" => "needs_choice", "reason" => "same_time") if kobo_time == observed

      queued(candidate)
    end

    def queued(candidate)
      candidate.merge("status" => "queued", "bookmark_at" => candidate.fetch("observed_at"))
    end

    def queue!(outbound)
      @device.with_lock do
        return unless @device.receive_progress?

        current = @device.user.consumer_progresses.find_by(book_id: @delivery.book_id)
        delivery = @device.kobo_deliveries.find(@delivery.id)
        unless current && current.version == outbound["progress_version"] && current.client_mutation_id == outbound["progress_mutation_id"] &&
            delivery.revision_id == @delivery.revision_id
          return
        end
        previous = delivery.progress_outbound
        if previous && SENDABLE.include?(previous["status"]) && previous.values_at("key", "span", "bookmark_at") == outbound.values_at("key", "span", "bookmark_at")
          return @delivery.progress_outbound = previous
        end

        @device.increment(:sync_revision)
        @device.save!
        delivery.update_columns(sync_revision: @device.sync_revision, progress_outbound: outbound.merge(
          "queued_at" => Time.current.utc.iso8601(3), "checked_at" => Time.current.utc.iso8601(3)))
        @delivery.progress_outbound = delivery.progress_outbound
        @delivery.sync_revision = delivery.sync_revision
      end
      @delivery.progress_outbound
    end

    def record(result)
      result = result.merge("checked_at" => Time.current.utc.iso8601(3))
      @delivery.update_columns(progress_outbound: result)
      result
    end
  end
end
