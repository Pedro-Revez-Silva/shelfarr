class Consumer::AudioTimeline
  MAX_CHAPTERS = 512
  MAX_TITLE_BYTES = 320
  PROBE_BUDGET = 2.0

  class Invalid < StandardError; end

  def initialize(book)
    @book = book
    @library = Consumer::LibraryAssets.new(book)
  end

  def for_assets(assets)
    return {} unless @book.audiobook?

    saved = AudioChapterOverride.where(book: @book, asset_id: assets.map(&:id)).index_by(&:asset_id)
    deadline = clock + PROBE_BUDGET
    assets.each_with_object({}) do |asset, timelines|
      break timelines if clock >= deadline

      data = embedded(asset, deadline: deadline)
      next unless data && !RemoteResult.failed?(data)

      timelines[asset.id] = data.slice(:duration_seconds, :chapters)
      timelines[asset.id][:chapters] = saved[asset.id].chapters if saved.key?(asset.id)
    end
  end

  def embedded(asset, deadline: clock + PROBE_BUDGET)
    return unless @book.audiobook?

    key = [ "audio-timeline-v1", asset.id ]
    cached = Rails.cache.read(key)
    return if cached == false
    return cached if cached
    return if deadline <= clock

    file = @library.open_generation(asset)
    raw = AudiobookProbeService.timeline(file, timeout: [ deadline - clock, 0.05 ].max)
    return raw if RemoteResult.failed?(raw)

    data = normalize(raw)
    Rails.cache.write(key, data || false, expires_in: data ? 7.days : 30.seconds)
    data
  rescue Consumer::LibraryAssets::Unavailable => error
    RemoteResult::Failed.new(error)
  ensure
    file&.close
  end

  def self.validated(chapters, duration:)
    raise Invalid unless duration && chapters.is_a?(Array) && chapters.length.between?(1, MAX_CHAPTERS)

    last_end = 0
    chapters.map do |chapter|
      raise Invalid unless chapter.is_a?(Hash) && chapter.keys.sort == %w[end_seconds start_seconds title]

      start = chapter["start_seconds"]
      finish = chapter["end_seconds"]
      title = chapter["title"]
      raise Invalid unless (title.nil? || (title.is_a?(String) && title.bytesize <= MAX_TITLE_BYTES && !title.match?(/[[:cntrl:]]/))) &&
        start.is_a?(Numeric) && finish.is_a?(Numeric) && start.finite? && finish.finite? &&
        start >= last_end && finish > start && finish <= duration

      last_end = finish
      { "title" => title&.strip.presence, "start_seconds" => start.to_f, "end_seconds" => finish.to_f }
    end
  end

  private

  def normalize(raw)
    return unless raw && Array(raw["streams"]).any? { |stream| stream["codec_type"] == "audio" }

    duration = Float(raw.dig("format", "duration"), exception: false)
    duration = nil unless duration&.finite? && duration.positive?
    tags = (raw.dig("format", "tags") || {}).transform_keys(&:downcase)
    asin = tags["audible_asin"].presence || tags["asin"]
    asin = asin&.upcase if asin&.match?(/\A[A-Z0-9]{10}\z/i)
    chapters = Array(raw["chapters"]).first(MAX_CHAPTERS + 1).map do |chapter|
      title = chapter.dig("tags", "title")&.unicode_normalize&.gsub(/[[:cntrl:]]/, " ")&.byteslice(0, MAX_TITLE_BYTES)&.scrub("")
      { "title" => title, "start_seconds" => Float(chapter["start_time"], exception: false),
        "end_seconds" => Float(chapter["end_time"], exception: false) }
    end
    checked = safe_chapters(chapters, duration)
    { duration_seconds: duration, chapters: RemoteResult.failed?(checked) ? [] : checked, asin: asin&.match?(/\A[A-Z0-9]{10}\z/) ? asin : nil }
  end

  def safe_chapters(chapters, duration)
    self.class.validated(chapters, duration: duration)
  rescue Invalid => error
    RemoteResult::Failed.new(error)
  end

  def clock
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
