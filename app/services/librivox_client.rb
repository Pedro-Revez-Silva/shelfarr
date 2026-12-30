# frozen_string_literal: true

require "uri"

class LibrivoxClient
  class Error < StandardError; end
  class ConnectionError < Error; end
  class NotConfiguredError < Error; end
  class ConfigurationError < Error; end

  Result = Data.define(
    :id, :title, :author, :language, :year,
    :file_type, :download_url, :info_url, :duration
  ) do
    def downloadable?
      download_url.present?
    end

    def language_display_name
      return nil if language.blank?

      ReleaseParserService.language_info(language)&.dig(:name) || language
    end
  end

  DEFAULT_BASE_URL = "https://librivox.org"
  ALLOWED_BASE_URL_SCHEMES = %w[http https].freeze
  AUTHOR_FALLBACK_LIMIT = 50
  MIN_SHORT_TITLE_LENGTH = 4
  EXACT_MATCH_SCORE_THRESHOLD = 95
  LEADING_ARTICLE_PATTERN = /\A(?:(?:the|a|an|le|la|les|un|une|una|uno|der|die|das|ein|eine|el|los|las|il|lo|gli|de|het|een|os|as|um|uma)\s+|l['’]\s*)/i
  SUBTITLE_SEPARATOR_PATTERN = /\s*(?::|;|–|—|\s-\s)\s*/
  AUTHOR_HONORIFICS = %w[sir dr mr mrs ms miss rev st saint prof professor lord lady].freeze

  class << self
    def configured?
      SettingsService.librivox_configured?
    end

    def test_connection
      search(title: nil, limit: 1)
      true
    rescue Error => e
      Rails.logger.error "[LibrivoxClient] Connection test failed: #{e.message}"
      RemoteResult::Failed.new(e)
    end

    def search(title:, author: nil, language: nil, limit: nil)
      ensure_configured!

      result_limit = limit || SettingsService.get(:librivox_search_limit, default: 20)
      title_candidates = title_query_candidates(title)

      if title_candidates.empty?
        params = {}
        if author.present?
          last_name = author_last_name(author)
          params["author"] = last_name if last_name.present?
        end
        body = fetch_books(params: params, limit: result_limit)
        return [] unless body

        return parse_results(body, language: language)
      end

      collected = []
      title_candidates.each do |title_query|
        body = fetch_books(params: { "title" => title_query }, limit: result_limit)
        next unless body

        scored = parse_scored_matching_results(body, title: title, author: author, language: language)
        next if scored.empty?

        collected = merge_scored_results(collected, scored)
        if collected.any? { |entry| entry[:score] >= EXACT_MATCH_SCORE_THRESHOLD }
          return cap_results(rank_scored_results(collected), result_limit)
        end
      end

      return cap_results(rank_scored_results(collected), result_limit) if collected.any?

      if author.present?
        last_name = author_last_name(author)
        if last_name.present?
          fallback_limit = [ result_limit.to_i, AUTHOR_FALLBACK_LIMIT ].max
          body = fetch_books(params: { "author" => last_name }, limit: fallback_limit)
          if body
            matched = parse_matching_results(body, title: title, author: author, language: language)
            return cap_results(matched, result_limit)
          end
        end
      end

      []
    rescue JSON::ParserError => e
      raise ConnectionError, "Failed to parse LibriVox response: #{e.message}"
    end

    def reset_connection!
      @connection = nil
      @connection_settings_key = nil
    end

    def release_unconfigured_connection!
      reset_connection! unless configured?
    end

    private

    def ensure_configured!
      unless configured?
        reset_connection!
        raise NotConfiguredError, "LibriVox is not enabled"
      end

      base_url
    end

    # Faraday keeps the URL it was built with. A job process does not see
    # reset_connection! from the web process, so rebuild when it changes.
    def connection
      ensure_configured!
      settings_key = connection_settings_key
      return @connection if @connection && @connection_settings_key == settings_key

      built = Faraday.new(url: settings_key) do |f|
        f.request :url_encoded
        f.response :json, parser_options: { symbolize_names: false }, content_type: /\bjson$/
        f.adapter Faraday.default_adapter
        f.headers["User-Agent"] = "Shelfarr/1.0"
        f.options.timeout = 30
        f.options.open_timeout = 10
      end
      @connection = built
      @connection_settings_key = settings_key
      built
    end

    def connection_settings_key
      base_url
    end

    def request
      yield
    rescue Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::SSLError => e
      raise ConnectionError, "Failed to connect to LibriVox: #{e.message}"
    rescue URI::Error, ArgumentError => e
      raise ConnectionError, "Invalid LibriVox URL: #{e.message}"
    end

    def base_url
      normalize_base_url(SettingsService.get(:librivox_url, default: DEFAULT_BASE_URL))
    end

    def normalize_base_url(url)
      value = url.to_s.strip.presence || DEFAULT_BASE_URL
      uri = URI.parse(value)

      unless ALLOWED_BASE_URL_SCHEMES.include?(uri.scheme) && uri.host.present?
        raise ConfigurationError, "LibriVox URL must be a valid http or https URL"
      end

      if uri.path.present? && uri.path != "/"
        raise ConfigurationError, "LibriVox URL must not include a path"
      end

      if uri.query.present? || uri.fragment.present? || uri.userinfo.present?
        raise ConfigurationError, "LibriVox URL must only include the site origin"
      end

      uri.to_s.delete_suffix("/")
    rescue URI::InvalidURIError => e
      raise ConfigurationError, "LibriVox URL is invalid: #{e.message}"
    end

    def fetch_books(params:, limit:)
      response = request do
        connection.get("/api/feed/audiobooks/") do |req|
          req.params["format"] = "json"
          req.params["extended"] = "1"
          req.params["coverart"] = "1"
          req.params["limit"] = limit
          params.each { |key, value| req.params[key] = value }
        end
      end

      return nil if response.status == 404

      raise ConnectionError, "LibriVox search failed with status #{response.status}" unless response.status == 200

      response.body
    end

    def title_query_candidates(title)
      base = normalize_title_input(title)
      return [] if base.blank?

      raw_candidates = [ base ]
      stripped = strip_leading_article(base)
      raw_candidates << stripped if stripped.present?
      short = short_title(base)
      if short.present?
        raw_candidates << short
        short_stripped = strip_leading_article(short)
        raw_candidates << short_stripped if short_stripped.present? && short_stripped.length >= MIN_SHORT_TITLE_LENGTH
      end
      raw_candidates.compact_blank.uniq(&:downcase).map { |candidate| "^#{candidate}" }
    end

    def normalize_title_input(title)
      title.to_s.strip.sub(/\A\^+\s*/, "").squish
    end

    def strip_leading_article(text)
      stripped = text.to_s.sub(LEADING_ARTICLE_PATTERN, "").strip
      return nil if stripped.blank? || stripped.casecmp?(text.to_s.strip)

      stripped
    end

    def raw_short_title(text)
      short = text.to_s.split(SUBTITLE_SEPARATOR_PATTERN, 2).first.to_s.squish
      return nil if short.blank? || short.casecmp?(text.to_s.squish)

      short
    end

    def short_title(text)
      short = raw_short_title(text)
      return nil if short.blank? || short.length < MIN_SHORT_TITLE_LENGTH

      short
    end

    def parse_matching_results(body, title:, author:, language:)
      rank_scored_results(parse_scored_matching_results(body, title: title, author: author, language: language))
    end

    def parse_scored_matching_results(body, title:, author:, language:)
      data = body.is_a?(Hash) ? body : JSON.parse(body)
      books = Array(data["books"])
      requested_language = language.to_s.presence
      books.filter_map do |book|
        result = parse_book(book)
        next unless result&.downloadable?
        next if requested_language.present? && result.language.present? && result.language != requested_language
        next if author.present? && !author_matches?(author, book["authors"])

        score = title_match_score(title, result.title)
        next if score <= 0

        { result: result, score: score }
      end
    end

    def merge_scored_results(existing, incoming)
      merged = existing.dup
      incoming.each do |entry|
        current_index = merged.index { |current| current[:result].id == entry[:result].id }
        if current_index
          merged[current_index] = entry if entry[:score] > merged[current_index][:score]
        else
          merged << entry
        end
      end
      merged
    end

    def rank_scored_results(scored)
      scored.sort_by.with_index { |entry, index| [ -entry[:score], index ] }.map { |entry| entry[:result] }
    end

    def cap_results(results, limit)
      limit.to_i.positive? ? results.first(limit.to_i) : results
    end

    def split_author_names(author)
      raw = author.to_s.strip
      return [] if raw.blank?

      raw.split(/\s*(?:;|&|\band\b)\s*/i).flat_map do |segment|
        split_comma_author_segment(segment.strip)
      end.compact_blank
    end

    def split_comma_author_segment(segment)
      return [] if segment.blank?
      return [ segment ] unless segment.include?(",")

      parts = segment.split(",").map(&:strip).compact_blank
      return [] if parts.empty?
      return parts if parts.size > 2

      if parts.size == 2 && comma_separated_coauthors?(parts.first, parts.last)
        parts
      else
        [ segment ]
      end
    end

    def comma_separated_coauthors?(left, right)
      left_tokens = author_name_tokens(left)
      right_tokens = author_name_tokens(right)
      left_tokens.size >= 2 && right_tokens.size >= 2 && right_tokens.last.length > 1
    end

    def author_matches?(requested_author, book_authors)
      candidate_names = Array(book_authors).filter_map { |entry| [ entry["first_name"], entry["last_name"] ].compact_blank.join(" ").presence }
      return true if candidate_names.empty?

      requested_names = split_author_names(requested_author)
      return true if requested_names.empty?

      requested_names.any? do |requested_name|
        candidate_names.any? { |candidate_name| same_author_name?(requested_name, candidate_name) }
      end
    end

    def same_author_name?(requested_name, candidate_name)
      requested = parse_author_name_parts(requested_name)
      candidate = parse_author_name_parts(candidate_name)
      return false if requested[:last].blank? || candidate[:last].blank?
      return false unless requested[:last] == candidate[:last]

      given_names_compatible?(requested[:given], candidate[:given])
    end

    def given_names_compatible?(requested_given, candidate_given)
      return true if requested_given.empty? || candidate_given.empty?
      return true if given_name_sequence_matches?(requested_given, candidate_given)
      return true if leading_initial_dropped_match?(requested_given, candidate_given)
      return true if leading_initial_dropped_match?(candidate_given, requested_given)

      false
    end

    def leading_initial_dropped_match?(with_initial, other)
      return false unless with_initial.size > 1 && with_initial.first.length == 1 && with_initial[1].length > 1

      given_name_sequence_matches?(with_initial.drop(1), other)
    end

    def given_name_sequence_matches?(left, right)
      return false if left.empty? || right.empty?

      shorter, longer = left.size <= right.size ? [ left, right ] : [ right, left ]
      return false unless given_name_token_matches?(shorter.first, longer.first)

      long_index = 1
      shorter.drop(1).all? do |token|
        matched_index = (long_index...longer.size).find { |index| given_name_token_matches?(token, longer[index]) }
        next false unless matched_index

        long_index = matched_index + 1
        true
      end
    end

    def parse_author_name_parts(name)
      raw = name.to_s.strip
      if raw.include?(",")
        left, right = raw.split(",", 2)
        last_tokens = author_name_tokens(left)
        given_tokens = author_name_tokens(right) - AUTHOR_HONORIFICS
        { last: last_tokens.last, given: given_tokens + (last_tokens[0...-1] - AUTHOR_HONORIFICS) }
      else
        tokens = author_name_tokens(raw)
        { last: tokens.last, given: tokens[0...-1] - AUTHOR_HONORIFICS }
      end
    end

    def author_name_tokens(text)
      TitleKey.fold(text.to_s).scan(/[\p{L}\p{N}]+/)
    end

    def given_name_token_matches?(left, right)
      left == right || (left.length == 1 && right.start_with?(left)) || (right.length == 1 && left.start_with?(right))
    end

    def title_match_score(requested_title, candidate_title)
      return 0 if SequenceMarker.conflict?(requested_title, candidate_title)

      candidate_core = normalized_core_title(candidate_title)
      return 0 if candidate_core.blank?

      fallback_requested_cores(requested_title).each_with_index.filter_map do |requested_core, idx|
        score = core_title_match_score(requested_core, candidate_core)
        next if score.zero?

        idx.zero? ? score : [ score - 5, 1 ].max
      end.max || 0
    end

    def normalized_core_title(text)
      cleaned = normalize_title_input(text)
      without_article = strip_leading_article(cleaned) || cleaned
      canonical = TitleKey.new(without_article.gsub("&", " and ")).canonical
      strip_leading_article(canonical) || canonical
    end

    def fallback_requested_cores(requested_title)
      base = normalize_title_input(requested_title)
      cores = [ normalized_core_title(base) ]
      short = raw_short_title(base)
      cores << normalized_core_title(short) if short.present?
      cores.compact_blank.uniq
    end

    def core_title_match_score(requested_core, candidate_core)
      return 0 if requested_core.blank? || candidate_core.blank?
      return 100 if candidate_core == requested_core
      return 90 if candidate_core.start_with?("#{requested_core} ") && specific_enough_for_partial_match?(requested_core)
      return 85 if requested_core.start_with?("#{candidate_core} ") && specific_enough_for_partial_match?(candidate_core)
      return 80 if specific_enough_for_partial_match?(requested_core) && word_boundary_contains?(candidate_core, requested_core)

      0
    end

    def specific_enough_for_partial_match?(core)
      core.split.size >= 2 || core.length >= MIN_SHORT_TITLE_LENGTH
    end

    def word_boundary_contains?(haystack, needle)
      haystack.match?(/(?:\A|\s)#{Regexp.escape(needle)}(?:\s|\z)/)
    end

    def parse_results(body, language:)
      data = body.is_a?(Hash) ? body : JSON.parse(body)
      books = Array(data["books"])
      requested_language = language.to_s.presence

      books.filter_map do |book|
        result = parse_book(book)
        next unless result&.downloadable?
        next if requested_language.present? && result.language.present? && result.language != requested_language

        result
      end
    end

    def parse_book(book)
      id = book["id"].to_s
      title = book["title"].to_s.strip
      download_url = normalize_download_url(book["url_zip_file"])
      return if id.blank? || title.blank? || download_url.blank?

      Result.new(
        id: id,
        title: title,
        author: author_name(book["authors"]),
        language: language_code(book["language"]),
        year: book["copyright_year"].presence,
        file_type: "audiobook zip",
        download_url: download_url,
        info_url: book["url_librivox"].presence || book["url_project"].presence,
        duration: book["totaltime"].presence
      )
    end

    def author_name(authors)
      first = Array(authors).first
      return if first.blank?

      [ first["first_name"], first["last_name"] ].compact_blank.join(" ").presence
    end

    def author_last_name(author)
      first_author = split_author_names(author).first
      return nil if first_author.blank?
      return first_author.split(",", 2).first.to_s.strip.presence if first_author.include?(",")

      first_author.split(/\s+/).last.presence
    end

    def normalize_download_url(url)
      url.to_s.strip.gsub(" ", "%20")
    end

    def language_code(value)
      normalized = value.to_s.strip.downcase
      return if normalized.blank?

      ReleaseParserService::LANGUAGES.find do |_, info|
        info[:name].downcase == normalized
      end&.first
    end
  end
end
