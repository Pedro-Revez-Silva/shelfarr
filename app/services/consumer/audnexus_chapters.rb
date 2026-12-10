require "net/http"
require "timeout"
require "zlib"

class Consumer::AudnexusChapters
  class InvalidEdition < StandardError; end
  class Unavailable < StandardError; end

  REGIONS = %w[au ca de es fr in it jp us uk].freeze
  MAX_BYTES = 256.kilobytes
  SLOP = 3.0
  GENERIC_TITLE = /\A(?:chapter|track)\s*\d+\z/i

  def initialize(asin:, region:)
    raise InvalidEdition unless asin.is_a?(String) && asin.match?(/\A[A-Z0-9]{10}\z/) && REGIONS.include?(region)

    @asin = asin
    @region = region
  end

  def suggest(chapters)
    provider = lookup
    pairs = chapters.map do |chapter|
      [ chapter, aligned_range(provider, chapter) ]
    end
    return chapters if pairs.count { |_, matches| matches } < 2

    pairs.map do |chapter, matches|
      title = chapter["title"]
      next chapter unless matches && (title.blank? || GENERIC_TITLE.match?(title))

      names = matches.map { |match| match.fetch("title") }
      next chapter if names.any? { |name| name.blank? || GENERIC_TITLE.match?(name) }

      name = names.join(" / ")
      name.bytesize <= Consumer::AudioTimeline::MAX_TITLE_BYTES ? chapter.merge("title" => name) : chapter
    end
  end

  private

  def aligned_range(provider, chapter)
    starts = provider.each_index.select do |index|
      close?(provider[index].fetch("start_seconds"), chapter.fetch("start_seconds"))
    end
    return unless starts.one?

    candidates = provider.drop(starts.first).take(3)
    endings = candidates.each_index.select do |index|
      close?(candidates[index].fetch("end_seconds"), chapter.fetch("end_seconds"))
    end
    return unless endings.one?

    matched = candidates.first(endings.first + 1)
    return unless matched.each_cons(2).all? { |left, right| close?(left["end_seconds"], right["start_seconds"]) }

    matched
  end

  def close?(left, right)
    (left - right).abs <= SLOP
  end

  def lookup
    uri = URI::HTTPS.build(host: "api.audnex.us", path: "/books/#{@asin}/chapters", query: URI.encode_www_form(region: @region))
    payload = +""
    http = Net::HTTP.new(uri.host, uri.port, nil)
    http.use_ssl = true
    http.open_timeout = 3
    http.read_timeout = 3
    http.max_retries = 0
    Timeout.timeout(6) do
      http.request(Net::HTTP::Get.new(uri, "Accept" => "application/json")) do |response|
        raise Unavailable unless response.is_a?(Net::HTTPOK)

        response.read_body do |chunk|
          raise Unavailable if payload.bytesize + chunk.bytesize > MAX_BYTES

          payload << chunk
        end
      end
    end
    parse(payload)
  rescue JSON::ParserError, Timeout::Error, SocketError, SystemCallError, EOFError, IOError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse, Net::ProtocolError, Zlib::Error
    raise Unavailable
  end

  def parse(payload)
    response = JSON.parse(payload)
    raise Unavailable unless response.is_a?(Hash) && response.values_at("asin", "region", "isAccurate") == [ @asin, @region, true ]

    runtime = response["runtimeLengthMs"]
    entries = response["chapters"]
    raise Unavailable unless runtime.is_a?(Integer) && entries.is_a?(Array) && entries.length.between?(1, Consumer::AudioTimeline::MAX_CHAPTERS)

    chapters = entries.map do |entry|
      raise Unavailable unless entry.is_a?(Hash)

      offset, length, title = entry.values_at("startOffsetMs", "lengthMs", "title")
      raise Unavailable unless offset.is_a?(Integer) && length.is_a?(Integer) && title.is_a?(String)

      { "start_seconds" => offset / 1000.0, "end_seconds" => (offset + length) / 1000.0, "title" => title.gsub(/[[:cntrl:]]/, " ").byteslice(0, Consumer::AudioTimeline::MAX_TITLE_BYTES).scrub("") }
    end
    Consumer::AudioTimeline.validated(chapters, duration: runtime / 1000.0)
  rescue Consumer::AudioTimeline::Invalid
    raise Unavailable
  end
end
