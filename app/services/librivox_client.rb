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
  AUTHOR_HONORIFICS = %w[sir dr mr mrs ms miss rev saint prof professor lord lady].freeze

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

      title_results = collect_matching_results(
        title_candidates.map { |title_query| { "title" => title_query } },
        title: title,
        author: author,
        language: language,
        query_limit: result_limit,
        result_limit: result_limit
      )
      return title_results if title_results.any?

      if author.present?
        fallback_limit = [ result_limit.to_i, AUTHOR_FALLBACK_LIMIT ].max
        author_results = collect_matching_results(
          author_fallback_last_names(author).map { |last_name| { "author" => last_name } },
          title: title,
          author: author,
          language: language,
          query_limit: fallback_limit,
          result_limit: result_limit
        )
        return author_results if author_results.any?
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
    rescue Faraday::ParsingError => e
      raise ConnectionError, "Failed to parse LibriVox response: #{e.message}"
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

    def collect_matching_results(param_list, title:, author:, language:, query_limit:, result_limit:)
      collected = []
      param_list.each do |params|
        begin
          body = fetch_books(params: params, limit: query_limit)
          next unless body

          scored = parse_scored_matching_results(body, title: title, author: author, language: language)
        rescue ConnectionError, JSON::ParserError
          break if collected.any?

          raise
        end
        next if scored.empty?

        collected = merge_scored_results(collected, scored)
        if collected.any? { |entry| entry[:score] >= EXACT_MATCH_SCORE_THRESHOLD && entry[:author_match][:primary] } &&
            !unresolved_secondary_segments?(collected)
          break
        end
      end

      cap_results(rank_scored_results(collected), result_limit)
    end

    def segment_max_scores(scored, field)
      scores = {}
      scored.each do |entry|
        entry[:author_match][field].each do |segment|
          scores[segment] = [ scores[segment], entry[:score] ].compact.max
        end
      end
      scores
    end

    def unresolved_secondary_segments?(collected)
      confirmed_scores = segment_max_scores(collected, :confirmed_reversed_segments)
      collected.any? do |entry|
        secondary_segments = entry[:author_match][:secondary_evidence_segments]
        secondary_segments.any? && secondary_segments.any? do |segment|
          confirmed_score = confirmed_scores[segment]
          confirmed_score.nil? || confirmed_score < entry[:score]
        end
      end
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

    def parse_scored_matching_results(body, title:, author:, language:)
      data = body.is_a?(Hash) ? body : JSON.parse(body)
      books = Array(data["books"])
      requested_language = language.to_s.presence
      books.filter_map do |book|
        result = parse_book(book)
        next unless result&.downloadable?
        next if requested_language.present? && result.language.present? && result.language != requested_language
        author_match = author_match_info(author, book["authors"])
        next unless author_match

        score = title_match_score(title, result.title)
        next if score <= 0

        { result: result, score: score, author_match: author_match }
      end
    end

    def merge_scored_results(existing, incoming)
      merged = existing.dup
      incoming.each do |entry|
        current_index = merged.index { |current| current[:result].id == entry[:result].id }
        if current_index
          current = merged[current_index]
          entry_rank = [ entry[:author_match][:primary] ? 1 : 0, entry[:score] ]
          current_rank = [ current[:author_match][:primary] ? 1 : 0, current[:score] ]
          merged[current_index] = entry if (entry_rank <=> current_rank) > 0
        else
          merged << entry
        end
      end
      merged
    end

    def rank_scored_results(scored)
      confirmed_scores = segment_max_scores(scored, :confirmed_reversed_segments)
      direct_coauthor_scores = segment_max_scores(scored, :direct_coauthor_segments)
      filtered = scored.reject do |entry|
        next false if entry[:author_match][:primary]

        evidence = entry[:author_match][:secondary_evidence_segments]
        next false if evidence.empty?

        unstructured = entry[:author_match][:unstructured_compound_segments]
        evidence.all? do |segment|
          if unstructured.include?(segment)
            direct_score = direct_coauthor_scores[segment]
            direct_score && entry[:score] <= direct_score
          else
            confirmed_score = confirmed_scores[segment]
            confirmed_score && entry[:score] <= confirmed_score
          end
        end
      end

      filtered.sort_by.with_index { |entry, index| [ -entry[:score], index ] }.map { |entry| entry[:result] }
    end

    def cap_results(results, limit)
      limit.to_i.positive? ? results.first(limit.to_i) : results
    end

    def requested_author_parts(author)
      raw = author.to_s.strip
      return [] if raw.blank?

      raw.split(/\s*(?:;|&|\band\b)\s*/i).each_with_index.flat_map do |segment, segment_index|
        segment_author_parts(segment.strip, segment_index: segment_index)
      end.uniq
    end

    def segment_author_parts(segment, segment_index:)
      return [] if segment.blank?
      return [ parse_direct_author_name(segment, segment: segment_index) ] unless segment.include?(",")

      parts = segment.split(",").map(&:strip).compact_blank
      return [] if parts.empty?
      return parts.map { |part| parse_direct_author_name(part, segment: segment_index) } if parts.size > 2
      return [ parse_direct_author_name(parts.first, segment: segment_index) ] if parts.size == 1

      left, right = parts
      left_tokens = author_name_tokens(left)
      right_tokens = author_name_tokens(right)
      candidates = [ parse_reversed_author_name(left, right, segment: segment_index) ]
      if left_tokens.size >= 2 || right_tokens.size >= 2
        candidates << parse_direct_author_name(left, mononym: true, segment: segment_index, secondary: true)
        candidates << parse_direct_author_name(right, mononym: true, segment: segment_index, secondary: true)
      end
      candidates
    end

    def author_fallback_last_names(author)
      raw = author.to_s.strip
      return [] if raw.blank?

      raw.split(/\s*(?:;|&|\band\b)\s*/i).flat_map do |segment|
        segment_fallback_last_names(segment.strip)
      end.compact_blank.uniq(&:downcase)
    end

    def segment_fallback_last_names(segment)
      return [] if segment.blank?
      return [ segment.split(/\s+/).last ] unless segment.include?(",")

      parts = segment.split(",").map(&:strip).compact_blank
      return [] if parts.empty?
      return parts.map { |part| part.split(/\s+/).last } if parts.size > 2
      return [ parts.first.split(/\s+/).last ] if parts.size == 1

      left, right = parts
      left_tokens = author_name_tokens(left)
      right_tokens = author_name_tokens(right)
      if left_tokens.size >= 2
        [ left.split(/\s+/).last, left, right.split(/\s+/).last ]
      elsif right_tokens.size >= 2
        [ left, right.split(/\s+/).last ]
      else
        [ left ]
      end
    end

    def parse_direct_author_name(name, mononym: false, segment: nil, secondary: false)
      tokens = author_name_tokens(name)
      {
        last: tokens.last,
        surname_prefix: [],
        given: tokens[0...-1] - AUTHOR_HONORIFICS,
        mononym: mononym && tokens.size == 1,
        segment: segment,
        reversed: false,
        secondary: secondary
      }
    end

    def parse_reversed_author_name(left, right, segment:)
      last_tokens = author_name_tokens(left)
      surname_prefix = last_tokens[0...-1]
      given_tokens = author_name_tokens(right) - AUTHOR_HONORIFICS
      {
        last: last_tokens.last,
        surname_prefix: surname_prefix,
        given: given_tokens,
        mononym: false,
        segment: segment,
        reversed: true,
        secondary: false
      }
    end

    def candidate_author_parts(entry)
      last_tokens = author_name_tokens(entry["last_name"])
      if last_tokens.any?
        first_tokens = author_name_tokens(entry["first_name"]) - AUTHOR_HONORIFICS
        return {
          last: last_tokens.last,
          surname_prefix: [],
          given: first_tokens + last_tokens[0...-1],
          mononym: false,
          segment: nil,
          reversed: false,
          secondary: false,
          last_tokens: last_tokens
        }
      end

      full_name = entry["first_name"].to_s.strip
      return nil if full_name.blank?

      parse_direct_author_name(full_name).merge(last_tokens: [])
    end

    def author_match_info(requested_author, book_authors)
      return { primary: true, confirmed_reversed_segments: [], secondary_evidence_segments: [], direct_coauthor_segments: [], unstructured_compound_segments: [] } if requested_author.blank?

      candidates = Array(book_authors).filter_map { |entry| candidate_author_parts(entry) }
      return { primary: false, confirmed_reversed_segments: [], secondary_evidence_segments: [], direct_coauthor_segments: [], unstructured_compound_segments: [] } if candidates.empty?

      requested = requested_author_parts(requested_author)
      return { primary: true, confirmed_reversed_segments: [], secondary_evidence_segments: [], direct_coauthor_segments: [], unstructured_compound_segments: [] } if requested.empty?

      matched_pairs = requested.flat_map do |requested_part|
        candidates.select { |candidate_part| author_parts_compatible?(requested_part, candidate_part) }
          .map { |candidate_part| [ requested_part, candidate_part ] }
      end
      return nil if matched_pairs.empty?

      confirmed_reversed_segments = matched_pairs.filter_map do |requested_part, candidate_part|
        candidate_given = candidate_given_for(requested_part, candidate_part)
        next unless requested_part[:reversed] &&
          requested_part[:given].any? &&
          candidate_given.any? &&
          structured_compound_surname?(requested_part, candidate_part)

        requested_part[:segment]
      end.uniq

      primary_segments = matched_pairs.filter_map do |requested_part, candidate_part|
        candidate_given = candidate_given_for(requested_part, candidate_part)
        next if requested_part[:secondary]
        if requested_part[:reversed]
          next unless structured_compound_surname?(requested_part, candidate_part) &&
            (requested_part[:given].empty? || candidate_given.any?)
        end

        requested_part[:segment]
      end.uniq

      primary = primary_segments.any?

      direct_coauthor_segments = matched_pairs.filter_map do |requested_part, _|
        next unless requested_part[:secondary]

        requested_part[:segment]
      end.uniq

      unstructured_compound_segments = matched_pairs.filter_map do |requested_part, candidate_part|
        segment = requested_part[:segment]
        next unless requested_part[:reversed] && !structured_compound_surname?(requested_part, candidate_part)
        next if primary_segments.include?(segment) || direct_coauthor_segments.include?(segment)

        segment
      end.uniq

      secondary_evidence_segments = matched_pairs.filter_map do |requested_part, _|
        segment = requested_part[:segment]
        next if primary_segments.include?(segment)

        segment
      end.uniq

      {
        primary: primary,
        confirmed_reversed_segments: confirmed_reversed_segments,
        secondary_evidence_segments: secondary_evidence_segments,
        direct_coauthor_segments: direct_coauthor_segments,
        unstructured_compound_segments: primary ? [] : unstructured_compound_segments
      }
    end

    def candidate_given_for(requested, candidate)
      prefix = requested[:surname_prefix]
      return candidate[:given] if prefix.blank?

      requested_surname = prefix + [ requested[:last] ]
      if candidate[:last_tokens].present?
        return nil unless candidate[:last_tokens].size <= requested_surname.size &&
          requested_surname.last(candidate[:last_tokens].size) == candidate[:last_tokens]
      end
      return nil unless candidate[:given].size >= prefix.size && candidate[:given].last(prefix.size) == prefix

      candidate[:given][0...-prefix.size]
    end

    def structured_compound_surname?(requested_part, candidate_part)
      prefix = requested_part[:surname_prefix]
      return true if prefix.blank?

      candidate_part[:last_tokens] == prefix + [ requested_part[:last] ]
    end

    def author_parts_compatible?(requested, candidate)
      return false if requested[:last].blank? || candidate[:last].blank?
      return false unless requested[:last] == candidate[:last]
      return candidate[:given].empty? if requested[:mononym]

      candidate_given = candidate_given_for(requested, candidate)
      return false if candidate_given.nil?

      given_names_compatible?(requested[:given], candidate_given)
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
      value = author.to_s.strip
      return value.split(",", 2).first.to_s.strip.presence if value.include?(",")

      value.split(/\s+/).last.presence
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
