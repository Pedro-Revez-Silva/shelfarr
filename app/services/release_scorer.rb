# frozen_string_literal: true

class ReleaseScorer
  COMIC_ISSUE_EXACT_BONUS = 15
  COMIC_ISSUE_UNKNOWN_MAX_SCORE = 49
  FILE_SIZE_OUT_OF_RANGE_PENALTY = -40
  COMIC_ISSUE_VALUE_PATTERN = '\d+(?:\.\d+)?(?:[a-z]|-[a-z])?'

  WEIGHTS = {
    title: 40,      # How well does the release title match the book title?
    author: 20,     # Is the author name present in the release title?
    language: 25,   # Does it match the requested language?
    format: 10,     # Does the format (audiobook/ebook) match?
    health: 5
  }.freeze

  RELEASE_NOISE_WORDS = %w[
    epub pdf mobi azw azw3 fb2 ebook audiobook audio cbr cbz m4a m4b mp3 flac
    retail proper repack vbr unabridged abridged
    novel novels graphic comic comics manga
    file files cd cds disc discs
    hour hours hr hrs min mins minute minutes kbps
    chapters chaptered single collected
    edition editions printing reprint revised updated complete
    published publication copyright
    read narrated narrator
    volume
  ].freeze
  RELEASE_STOPWORDS = %w[a an the of and or to for by with from in on at as].freeze
  TRAILING_SCENE_GROUP = /
    (?<=[\.\-\s_])
    (?:epub|ebook|pdf|mobi|azw3|azw|fb2|m4b|m4a|mp3|flac|retail|cbr|cbz)
    (?:[\.\-\s_]+(?:epub|ebook|pdf|mobi|azw3|azw|fb2|m4b|m4a|mp3|flac|retail|cbr|cbz))*
    -
    [A-Za-z][A-Za-z0-9]{1,30}
    \s*\z
  /ix
  BRACKETED_ARCHIVE_TAG = /[\(\[]\s*(?:audiobook\s+)?zip\s*[\)\]]/i
  TRAILING_ZIP_EXTENSION = /\.zip(?![[:alnum:]])/i
  BRACKETED_NARRATOR_CREDIT = /[\(\[]\s*(?:(?:read|narrated)\s+by|narrator\s*[:\-])\s+[^\)\]]+[\)\]]/i
  DELIMITED_NARRATOR_CREDIT = /
    (?:\s+-\s+|\s*,\s*)
    (?:read|narrated)\s+by\s+
    [[:alpha:]][[:alpha:]\s.'\-]{1,60}
    (?=\s*(?:[\(\[\-|]|\b(?:english|eng|m4b|m4a|mp3|flac|audiobook|unabridged|abridged)\b|\z))
  /ix
  BRACKETED_SERIES_QUALIFIER = /
    [\(\[]
    \s*
    (?<series>[^\)\]]+?)
    \s*(?:,\s*)?
    (?:book|vol\.?|volume|part|tome|band|tomo|deel|\#)
    \s*0*(?<number>\d+)
    \s*
    [\)\]]
  /ix
  DERIVATIVE_SERIES_WORDS = %w[
    reimagining reimaginings variation variations parody parodies
    companion companions guide guides summary summaries workbook workbooks
    sequel sequels spinoff spinoffs retelling retellings annotated
    fan fanfic fanfiction tribute homage
    bundle omnibus boxset collection trilogy
    zombies kitties vampires
  ].to_set.freeze
  LEADING_SERIES_ARTICLE = /\A(?:the|a|an)\s+/i
  private_constant :RELEASE_NOISE_WORDS, :RELEASE_STOPWORDS, :TRAILING_SCENE_GROUP,
    :BRACKETED_ARCHIVE_TAG, :TRAILING_ZIP_EXTENSION, :BRACKETED_NARRATOR_CREDIT,
    :DELIMITED_NARRATOR_CREDIT, :BRACKETED_SERIES_QUALIFIER,
    :DERIVATIVE_SERIES_WORDS, :LEADING_SERIES_ARTICLE

  Result = Data.define(:total, :breakdown, :detected_languages, :detected_format, :total_before_file_size) do
    def initialize(total:, breakdown:, detected_languages:, detected_format:, total_before_file_size: total)
      super(
        total: total,
        breakdown: breakdown,
        detected_languages: detected_languages,
        detected_format: detected_format,
        total_before_file_size: total_before_file_size
      )
    end

    def high_confidence?
      total >= 90
    end

    def medium_confidence?
      total >= 70 && total < 90
    end

    def low_confidence?
      total < 70
    end
  end

  def initialize(search_result, request)
    @search_result = search_result
    @request = request
    @book = request.book
    @parsed = ReleaseParserService.parse(search_result.title)
    @format_preferences = FormatPreferenceService.evaluate(title: search_result.title, book_type: @book.book_type, parsed: @parsed)
    @comic_issue_match = classify_comic_issue_match
  end

  def score
    issue_status = @comic_issue_match&.fetch(:status, nil)
    format_score = calculate_format_score
    size_limit = file_size_limit
    auto_select_allowed = @format_preferences.auto_select_allowed &&
      !explicit_format_conflict? &&
      !ambiguous_title_alias_match? &&
      !sequel_title_conflict? &&
      !extra_title_words? &&
      (@comic_issue_match.nil? || issue_status == :exact) &&
      size_limit[:allowed]
    breakdown = {
      title: calculate_title_score,
      author: calculate_author_score,
      language: calculate_language_score,
      format: format_score,
      health: calculate_health_score,
      preference_adjustment: @format_preferences.score_adjustment,
      file_size_adjustment: size_limit[:adjustment],
      file_size_status: size_limit[:status],
      auto_select_allowed: auto_select_allowed,
      extension: @format_preferences.matched_extension,
      extensions: @format_preferences.detected_extensions,
      audiobook_structure: @format_preferences.audiobook_structure,
      audio_bitrate_kbps: @format_preferences.audio_bitrate_kbps
    }
    if @comic_issue_match
      breakdown.merge!(
        issue_match: @comic_issue_match[:status],
        requested_issue_number: @comic_issue_match[:requested],
        detected_issue_number: @comic_issue_match[:detected],
        issue_adjustment: comic_issue_adjustment
      )
    end

    base_total = WEIGHTS.sum do |key, weight|
      (breakdown[key] * weight) / 100.0
    end.round

    match_total = base_total + @format_preferences.score_adjustment + comic_issue_adjustment
    # Size comes off the capped score so a bonus above 100 cannot absorb the penalty.
    total_before_file_size = bounded_release_total(match_total, issue_status)
    total = bounded_release_total(total_before_file_size + size_limit[:adjustment], issue_status)

    Result.new(
      total: total,
      breakdown: breakdown,
      detected_languages: @parsed[:languages],
      detected_format: @parsed[:format],
      total_before_file_size: total_before_file_size
    )
  end

  class << self
    def score(search_result, request)
      new(search_result, request).score
    end

    def extra_title_words?(search_result, request)
      new(search_result, request).send(:extra_title_words?)
    end

    def file_size_assessment(size_bytes, book_type)
      limits = SettingsService.file_size_limits_for(book_type)
      min_bytes = limits[:min_bytes]
      max_bytes = limits[:max_bytes]
      return { adjustment: 0, status: nil, allowed: true } if min_bytes.nil? && max_bytes.nil?

      # Newznab and Jackett report enclosure length 0 when the size is unknown.
      return { adjustment: 0, status: "unknown", allowed: true } if size_bytes.nil? || size_bytes.to_i <= 0

      size = size_bytes.to_i
      if min_bytes && size < min_bytes
        out_of_range_file_size("below_min")
      elsif max_bytes && size > max_bytes
        out_of_range_file_size("above_max")
      else
        { adjustment: 0, status: "within", allowed: true }
      end
    end

    private

    def out_of_range_file_size(status)
      {
        adjustment: FILE_SIZE_OUT_OF_RANGE_PENALTY,
        status: status,
        allowed: false
      }
    end
  end

  private

  def calculate_title_score
    return 100 if @comic_issue_match&.fetch(:status, nil) == :exact

    # Every marker is rewritten to "volume N", so trigrams cannot tell
    # volume 2 from volume 3. A mismatched number is a different book.
    comparable = comparable_titles
    return 0 if comparable.empty?
    return 0 if sequel_title_conflict?

    release_key = release_title_key
    book_titles = comparable
      .map { |title| TitleKey.new(SequenceMarker.neutralize(title)).canonical }
      .reject(&:blank?)

    return 0 if release_key.canonical.blank? || book_titles.empty?

    # Localized/original title aliases are equivalent only as complete phrases.
    # Very short inferred titles are too collision-prone unless they lead the
    # release name (for example, "It" must not match "The Institute").
    if comparable.any? { |title| exact_normalized_title_match?(title) }
      100
    else
      book_titles.map { |title| trigram_similarity(release_key.canonical, title) }.max
    end
  end

  def exact_title_phrase_match?(release_title, book_title, short_title:)
    phrase_endings(release_title, book_title).any? do |ending|
      next false unless acceptable_phrase_position?(release_title, book_title, ending, short_title: short_title)

      !SequenceMarker.leading_sequel_numeral?(release_title[ending..].to_s.split, after_phrase: book_title.split)
    end
  end

  def acceptable_phrase_position?(release_title, book_title, ending, short_title:)
    return true unless short_title

    release_title == book_title ||
      (ending == book_title.length && release_title.start_with?("#{book_title} "))
  end

  def phrase_endings(release_title, book_title)
    return [] if book_title.blank?

    pattern = /(?:\A|\s)#{Regexp.escape(book_title)}(?=\z|\s)/
    endings = []
    offset = 0
    while (match = pattern.match(release_title, offset))
      endings << match.end(0)
      break if match.end(0) <= offset

      offset = match.end(0)
    end
    endings
  end

  def exact_normalized_title_match?(book_title)
    return false if SequenceMarker.conflict?(book_title, prepared_release_title)

    book_key = TitleKey.new(SequenceMarker.neutralize(book_title))
    release_key = release_title_key
    book_key.forms.any? do |title|
      release_key.forms.any? do |release_title|
        exact_title_phrase_match?(release_title, title, short_title: book_key.short?)
      end
    end
  end

  # The author credit is not part of the title, so initials cannot finish a
  # marker ("The Red Book C. G. Jung").
  def prepared_release_title
    @prepared_release_title ||= without_audiobook_file_count(
      SequenceMarker.without_recognised_metadata(
        SequenceMarker.without_author_credit(
          @search_result.title.to_s,
          author: @book.author,
          protected_title: @book.title
        ),
        preserve_title: @book.title
      )
    )
  end

  def without_audiobook_file_count(title)
    return title unless @parsed[:format] == :audiobook

    SequenceMarker.without_one_file_count(title, preserve_title: @book.title)
  end

  def comparable_titles
    @comparable_titles ||= SearchTitleVariantService.call(@book.title).reject { |title|
      SequenceMarker.conflict?(title, prepared_release_title)
    }
  end

  def sequel_title_conflict?
    return false if @comic_issue_match
    return @sequel_title_conflict if instance_variable_defined?(:@sequel_title_conflict)

    conflicting, compatible = comparable_titles.partition { |title| SequenceMarker.sequel_conflict?(title, prepared_release_title) }
    @sequel_title_conflict = comparable_titles.empty? ||
      (conflicting.any? && compatible.none? { |title| exact_normalized_title_match?(title) })
  end

  def release_title_key
    @release_title_key ||= TitleKey.new(SequenceMarker.neutralize(prepared_release_title))
  end

  def ambiguous_title_alias_match?
    variants = SearchTitleVariantService.call(@book.title)
    return false if variants.length < 3

    !exact_normalized_title_match?(@book.title)
  end

  def extra_title_words?
    return false if @comic_issue_match
    return false unless comparable_titles.any? { |title| exact_normalized_title_match?(title) }

    forms = TitleKey.new(SequenceMarker.neutralize(cleaned_release_title_for_extra_words)).forms
    return false if forms.empty?

    forms.all? { |form| leftover_title_tokens(form).any? }
  end

  def cleaned_release_title_for_extra_words
    cleaned = prepared_release_title
    cleaned = strip_matches_outside_title(cleaned, TRAILING_SCENE_GROUP)
    cleaned = strip_matches_outside_title(cleaned, BRACKETED_ARCHIVE_TAG)
    cleaned = strip_matches_outside_title(cleaned, TRAILING_ZIP_EXTENSION)
    ReleaseParserService::MULTI_LANGUAGE_PATTERNS.each do |pattern|
      cleaned = strip_matches_outside_title(cleaned, pattern)
    end
    cleaned = strip_matches_outside_title(cleaned, BRACKETED_NARRATOR_CREDIT)
    cleaned = strip_matches_outside_title(cleaned, DELIMITED_NARRATOR_CREDIT)
    cleaned = strip_unlisted_series_qualifiers(cleaned) if @book.series.blank?
    cleaned
  end

  def strip_matches_outside_title(source, pattern)
    return source unless pattern.match?(source)

    spans = protected_title_spans(source)
    source.gsub(pattern) do
      match = Regexp.last_match
      span = match.begin(0)...match.end(0)
      spans.any? { |title_span| spans_overlap?(span, title_span) } ? match[0] : " "
    end
  end

  def strip_unlisted_series_qualifiers(source)
    return source unless BRACKETED_SERIES_QUALIFIER.match?(source)

    spans = protected_title_spans(source)
    source.gsub(BRACKETED_SERIES_QUALIFIER) do
      match = Regexp.last_match
      span = match.begin(0)...match.end(0)
      if spans.any? { |title_span| spans_overlap?(span, title_span) } ||
          !legitimate_unlisted_series_qualifier?(match[:series], match[:number])
        match[0]
      else
        " "
      end
    end
  end

  def legitimate_unlisted_series_qualifier?(series_text, position_number)
    if @book.series_position.present? && @book.series_position.to_s.match?(/\A0*\d+\z/)
      return false unless @book.series_position.to_i == position_number.to_i
    end

    series_tokens = TitleKey.new(series_text).canonical.split
    return false if series_tokens.empty?
    return false if series_tokens.any? { |token| DERIVATIVE_SERIES_WORDS.include?(token) }

    disallowed_phrases = (title_phrase_lists + author_phrase_lists).reject(&:empty?)
    disallowed_phrases.none? { |phrase| contains_token_subsequence?(series_tokens, phrase) }
  end

  def contains_token_subsequence?(tokens, phrase)
    return false if phrase.empty? || phrase.length > tokens.length

    0.upto(tokens.length - phrase.length).any? { |index| tokens[index, phrase.length] == phrase }
  end

  def protected_title_spans(source)
    comparable_titles.flat_map do |title|
      words = title.to_s.scan(/[[:alnum:]]+/)
      next [] if words.empty?

      pattern = Regexp.new(
        "(?<![[:alnum:]])#{words.map { |word| Regexp.escape(word) }.join("[^[:alnum:]]+")}(?![[:alnum:]])",
        Regexp::IGNORECASE
      )
      spans = []
      offset = 0
      while (match = pattern.match(source, offset))
        spans << (match.begin(0)...match.end(0))
        break if match.end(0) <= offset

        offset = match.end(0)
      end
      spans
    end
  end

  def spans_overlap?(left, right)
    left.begin < right.end && right.begin < left.end
  end

  def leftover_title_tokens(form)
    tokens = form.split
    covered = covered_token_positions(tokens, covered_metadata_phrases)
    tokens.each_with_index.filter_map do |token, index|
      next if covered[index]
      next if ignorable_release_token?(token)

      token
    end
  end

  def covered_token_positions(tokens, phrases)
    covered = Array.new(tokens.length, false)
    phrases.each do |phrase|
      next if phrase.empty? || phrase.length > tokens.length

      0.upto(tokens.length - phrase.length) do |index|
        next unless tokens[index, phrase.length] == phrase
        next if covered[index, phrase.length].any?

        covered.fill(true, index, phrase.length)
      end
    end
    covered
  end

  def ignorable_release_token?(token)
    return true if token.match?(/\A\d+(?:kbps)?\z/)
    return true if RELEASE_STOPWORDS.include?(token)

    ignorable_release_tokens.include?(token)
  end

  def ignorable_release_tokens
    @ignorable_release_tokens ||= (RELEASE_NOISE_WORDS + ReleaseParserService.language_tokens).to_set
  end

  def covered_metadata_phrases
    @covered_metadata_phrases ||= metadata_phrase_lists.sort_by { |phrase| -phrase.length }
  end

  def metadata_phrase_lists
    (title_phrase_lists + author_phrase_lists + series_phrase_lists + supplemental_metadata_phrase_lists).reject(&:empty?).uniq
  end

  def title_phrase_lists
    @title_phrase_lists ||= phrase_lists_for(@book.title)
  end

  def author_phrase_lists
    @author_phrase_lists ||= SearchTitleVariantService.call(@book.author).flat_map do |variant|
      forms = TitleKey.new(SequenceMarker.neutralize(variant)).forms.map(&:split)
      reversed = forms.filter_map do |tokens|
        [ tokens.last, *tokens[0...-1] ] if tokens.length >= 2
      end
      comma_flipped = if variant.include?(",")
        surname, given = variant.split(",", 2).map(&:strip)
        if surname.present? && given.present?
          TitleKey.new(SequenceMarker.neutralize("#{given} #{surname}")).forms.map(&:split)
        else
          []
        end
      else
        []
      end
      forms + reversed + comma_flipped
    end.reject(&:empty?).uniq
  end

  def series_phrase_lists
    SearchTitleVariantService.call(@book.series).flat_map do |variant|
      candidates = [ variant ]
      stripped = variant.sub(LEADING_SERIES_ARTICLE, "")
      candidates << stripped if stripped.present? && stripped != variant
      candidates.flat_map { |candidate| TitleKey.new(SequenceMarker.neutralize(candidate)).forms.map(&:split) }
    end
  end

  def supplemental_metadata_phrase_lists
    [ @book.series_position, @book.narrator ].flat_map { |text| phrase_lists_for(text) }
  end

  def phrase_lists_for(text)
    SearchTitleVariantService.call(text).flat_map do |variant|
      TitleKey.new(SequenceMarker.neutralize(variant)).forms.map(&:split)
    end
  end

  def calculate_author_score
    return 50 if @comic_issue_match&.fetch(:status, nil) == :exact
    return 50 if @book.author.blank?  # Neutral if no author to match

    release_key = TitleKey.new(@search_result.title)
    author_key = TitleKey.new(@book.author)
    release_title = release_key.canonical
    author = author_key.canonical

    return 0 if release_title.blank? || author.blank?

    return 100 if release_key.substring_forms.any? do |title|
      author_key.substring_forms.any? { |name| title.include?(name) }
    end

    author_parts = author.split
    if author_parts.length > 1
      last_name = author_parts.last
      return 80 if release_title.include?(last_name) && last_name.length > 3
    end

    first_name = author_parts.first
    return 40 if release_title.include?(first_name) && first_name.length > 3

    0
  end

  # Language matching score (0-100)
  # 100 = matches requested, 50 = unknown/multi, 0 = wrong language
  def calculate_language_score
    requested_language = @request.language || SettingsService.get(:default_language)
    detected = @parsed[:languages]

    # Multi-language releases match any language
    return 100 if @parsed[:is_multi_language]

    # No language detected - treat as neutral (might match, might not)
    return 50 if detected.empty?

    return 100 if detected.include?(requested_language)

    0
  end

  def calculate_format_score
    detected = @parsed[:format]
    requested = @book.book_type&.to_sym

    return 50 if detected.nil?

    case requested
    when :audiobook
      detected == :audiobook ? 100 : 0
    when :ebook
      detected == :ebook ? 100 : 0
    when :comicbook
      detected == :comicbook ? 100 : 0
    else
      50
    end
  end

  # Health/availability score (0-100)
  # Based on seeders for torrents, always 100 for usenet
  def calculate_health_score
    # Usenet always has full availability
    return 100 if usenet?

    seeders = @search_result.seeders || 0

    # Normalize seeders to 0-100 scale
    # 0 seeders = 0, 1-5 = 20-60, 5-20 = 60-80, 20+ = 80-100
    case seeders
    when 0
      0
    when 1..5
      20 + (seeders * 8)
    when 6..20
      60 + ((seeders - 5) * 1.3).round
    else
      [ 80 + ((seeders - 20) * 0.2).round, 100 ].min
    end
  end

  def usenet?
    # Usenet results typically have download_url but no magnet and no seeders
    @search_result.download_url.present? &&
      @search_result.magnet_url.blank? &&
      @search_result.seeders.nil?
  end

  def file_size_limit
    self.class.file_size_assessment(@search_result.size_bytes, @book.book_type)
  end

  def bounded_release_total(value, issue_status)
    total = value.clamp(0, 100)
    total = [ total, COMIC_ISSUE_UNKNOWN_MAX_SCORE ].min if issue_status == :unknown
    total = 0 if issue_status == :mismatch
    total
  end

  def comic_issue_adjustment
    @comic_issue_match&.fetch(:status, nil) == :exact ? COMIC_ISSUE_EXACT_BONUS : 0
  end

  def classify_comic_issue_match
    requested = @book.issue_number_for_matching
    return unless requested

    detected = detect_comic_issue_number
    return { status: :unknown, requested: requested, detected: nil } unless detected
    return { status: :unknown, requested: requested, detected: detected[:value] } if detected[:ambiguous]

    normalized_requested = normalize_issue_number(requested)
    normalized_detected = normalize_issue_number(detected[:value])
    status = if normalized_requested == normalized_detected
      comic_issue_run_year_conflict?(detected) ? :unknown : :exact
    elsif numeric_issue_number?(normalized_requested) && numeric_issue_number?(normalized_detected)
      :mismatch
    else
      :unknown
    end

    { status: status, requested: requested, detected: detected[:value] }
  end

  def detect_comic_issue_number
    title = @search_result.title.to_s
    series_tokens = @book.series.to_s.downcase.scan(/[[:alnum:]]+/)
    return if series_tokens.empty?

    separator = '[\s._:–—-]'
    series_separator = "[\\s._:,&/'’()!?+\\[\\]–—-]"
    run_year = '(?:19|20)\d{2}'
    year_metadata = "(?:[\\(\\[]#{run_year}[\\)\\]]|#{run_year})"
    series_pattern = series_tokens.map { |token| Regexp.escape(token) }.join("#{series_separator}*")
    series_match = title.match(
      /\A#{separator}*(?:#{year_metadata}#{separator}+)*?(?<series>#{series_pattern})(?![[:alnum:]])/i
    )
    return unless series_match

    series_range = series_match.begin(:series)...series_match.end(:series)
    tail_offset = series_match.end(:series)
    tail = title[tail_offset..]
    marker = '(?:#|(?<![[:alnum:]])(?:issues?|no\.?|numbers?)(?![[:alnum:]])\s*#?\s*)'
    issue_value = COMIC_ISSUE_VALUE_PATTERN
    issue = "(?<issue>#{issue_value})"
    issue_terminator = '(?=\z|\s|[._:\(\[])'
    tail, consumed = extract_leading_comic_run_year(tail, separator:, marker:, issue_value:)
    tail_offset += consumed

    explicit = tail.match(/\A#{separator}*#{marker}\s*#{issue}#{issue_terminator}/i)
    if explicit
      return comic_issue_detection(
        explicit,
        tail,
        title: title,
        series_range: series_range,
        tail_offset: tail_offset,
        marker: marker,
        issue_value: issue_value
      )
    end

    plain = tail.match(/\A\s+#{issue}#{issue_terminator}/i)
    return unless plain
    return if plain[:issue].match?(/\A(?:19|20)\d{2}\z/)

    comic_issue_detection(
      plain,
      tail,
      title: title,
      series_range: series_range,
      tail_offset: tail_offset,
      marker: marker,
      issue_value: issue_value
    )
  end

  def extract_leading_comic_run_year(tail, separator:, marker:, issue_value:)
    wrapped = tail.match(/\A#{separator}*[\(\[](?<year>(?:19|20)\d{2})[\)\]]/)
    return [ tail[wrapped.end(0)..], wrapped.end(0) ] if wrapped

    plain = tail.match(
      /\A#{separator}*(?<year>(?:19|20)\d{2})(?=#{separator}+(?:#{marker})?#{issue_value}(?![[:alnum:]]))/i
    )
    return [ tail[plain.end(0)..], plain.end(0) ] if plain

    [ tail, 0 ]
  end

  def comic_issue_detection(match, tail, title:, series_range:, tail_offset:, marker:, issue_value:)
    issue_range = (tail_offset + match.begin(:issue))...(tail_offset + match.end(:issue))
    run_years = comic_run_years(title, excluded_ranges: [ series_range, issue_range ])
    remainder = tail[match.end(0)..]
    ambiguous = run_years.many? || additional_comic_issue?(remainder, marker:, issue_value:, run_years:)

    { value: match[:issue], ambiguous: ambiguous, run_year: run_years.one? ? run_years.first : nil }
  end

  def comic_run_years(title, excluded_ranges:)
    title.to_enum(
      :scan,
      /(?<![[:alnum:]])(?<year>(?:19|20)\d{2})(?![[:alnum:]])/
    ).filter_map do
      match = Regexp.last_match
      range = match.begin(:year)...match.end(:year)
      next if excluded_ranges.any? { |excluded| ranges_overlap?(range, excluded) }

      match[:year].to_i
    end.uniq
  end

  def ranges_overlap?(left, right)
    left.begin < right.end && right.begin < left.end
  end

  def additional_comic_issue?(tail, marker:, issue_value:, run_years:)
    return true if tail.match?(/#{marker}\s*#{issue_value}(?![[:alnum:]])/i)

    tail.to_enum(
      :scan,
      /(?<![[:alnum:]])(?<additional>#{issue_value})(?![[:alnum:]])/i
    ).any? do
      additional_comic_issue_value?(Regexp.last_match[:additional], run_years)
    end
  end

  def additional_comic_issue_value?(value, run_years)
    !value.match?(/\A(?:19|20)\d{2}\z/) || !run_years.include?(value.to_i)
  end

  def comic_issue_run_year_conflict?(detected)
    return false if detected[:run_year].blank?

    requested_year = @book.series_start_year
    return @book.comic_vine_id.to_s.start_with?("4000-") if requested_year.blank?

    detected[:run_year] != requested_year
  end

  def explicit_format_conflict?
    detected = @parsed[:format]
    requested = @book.book_type&.to_sym
    detected.present? && requested.in?([ :audiobook, :ebook, :comicbook ]) && detected != requested
  end

  def normalize_issue_number(value)
    normalized = value.to_s.delete_prefix("#").squish.downcase
    numeric_stem = normalized.match(/\A0*(\d+)((?:\.\d+)?(?:[a-z]|-[a-z])?)\z/i)
    return normalized unless numeric_stem

    "#{numeric_stem[1].to_i}#{numeric_stem[2]}"
  end

  def numeric_issue_number?(value)
    value.to_s.match?(/\A\d+\z/)
  end

  def trigram_similarity(str1, str2)
    return 100 if str1 == str2
    return 0 if str1.blank? || str2.blank?

    trigrams1 = to_trigrams(str1)
    trigrams2 = to_trigrams(str2)

    return 0 if trigrams1.empty? || trigrams2.empty?

    intersection = (trigrams1 & trigrams2).size
    union = (trigrams1 | trigrams2).size

    ((intersection.to_f / union) * 100).round
  end

  def to_trigrams(str)
    padded = "  #{str}  "
    (0..padded.length - 3).map { |i| padded[i, 3] }.to_set
  end
end
