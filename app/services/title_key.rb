# frozen_string_literal: true

class TitleKey
  WORD_PATTERN = /[\p{L}\p{N}][\p{L}\p{N}\p{M}]*/

  DECIMAL_DIGIT_ZERO = [
    0x0030, 0x0660, 0x06F0, 0x07C0, 0x0966, 0x09E6, 0x0A66, 0x0AE6,
    0x0B66, 0x0BE6, 0x0C66, 0x0CE6, 0x0D66, 0x0DE6, 0x0E50, 0x0ED0,
    0x0F20, 0x1040, 0x1090, 0x17E0, 0x1810, 0x1946, 0x19D0, 0x1A80,
    0x1A90, 0x1B50, 0x1BB0, 0x1C40, 0x1C50, 0xA620, 0xA8D0, 0xA900,
    0xA9D0, 0xA9F0, 0xAA50, 0xABF0, 0xFF10, 0x104A0, 0x10D30, 0x11066,
    0x110F0, 0x11136, 0x111D0, 0x112F0, 0x11450, 0x114D0, 0x11650,
    0x116C0, 0x11730, 0x118E0, 0x11950, 0x11C50, 0x11D50, 0x11DA0,
    0x11F50, 0x16A60, 0x16AC0, 0x16B50, 0x1D7CE, 0x1D7D8, 0x1D7E2,
    0x1D7EC, 0x1D7F6, 0x1E140, 0x1E2F0, 0x1E4F0, 0x1E950, 0x1FBF0
  ].freeze

  ROMAN_NUMBER_TOKENS = {
    "II" => "2",
    "III" => "3",
    "IV" => "4",
    "V" => "5",
    "VI" => "6",
    "VII" => "7",
    "VIII" => "8",
    "IX" => "9",
    "X" => "10",
    "XI" => "11",
    "XII" => "12",
    "XIII" => "13",
    "XIV" => "14",
    "XV" => "15"
  }.freeze

  APOSTROPHE_CHARACTERS = "`'´’‘\u201B\u2032\u02BB\u02BC\uFF07\uFF40\u1FEF"
  QUOTE_CHARACTERS = "#{APOSTROPHE_CHARACTERS}\"\uFF02"
  APOSTROPHE_PATTERN = /[#{APOSTROPHE_CHARACTERS}]/
  APOSTROPHE_RUN_PATTERN = /[#{APOSTROPHE_CHARACTERS}]+/
  private_constant :APOSTROPHE_CHARACTERS, :QUOTE_CHARACTERS, :APOSTROPHE_PATTERN, :APOSTROPHE_RUN_PATTERN,
    :ROMAN_NUMBER_TOKENS, :DECIMAL_DIGIT_ZERO

  PhraseForm = Data.define(:tokens, :boundaries) do
    def phrase_matches(phrase_tokens, short_title:, respect_boundaries: true)
      return [] if phrase_tokens.empty? || phrase_tokens.length > tokens.length

      max_start = short_title ? 0 : tokens.length - phrase_tokens.length
      (0..max_start).filter_map do |start_index|
        end_index = start_index + phrase_tokens.length
        next if respect_boundaries && !(boundaries.include?(start_index) && boundaries.include?(end_index))
        next unless tokens[start_index, phrase_tokens.length] == phrase_tokens

        end_index
      end
    end
  end

  def initialize(text)
    @text = text.to_s
  end

  def canonical
    @canonical ||= number_tokens(spaced)
  end

  def stripped
    @stripped ||= number_tokens(collapsed)
  end

  def spaced
    @spaced ||= tokenize(without_quotes(@text))
  end

  def collapsed
    @collapsed ||= punctuationless(without_quotes(@text))
  end

  def forms
    @forms ||= (substring_forms + apostrophe_forms).compact_blank.uniq
  end

  def substring_forms
    @substring_forms ||= [ canonical, stripped ].compact_blank.uniq
  end

  def phrase_forms
    @phrase_forms ||= begin
      base_forms = substring_forms.map do |form|
        tokens = form.split
        PhraseForm.new(tokens: tokens, boundaries: (0..tokens.length).to_set)
      end
      apostrophe_form = apostrophe_phrase_form
      if apostrophe_form && base_forms.none? { |form| form.tokens == apostrophe_form.tokens }
        base_forms + [ apostrophe_form ]
      else
        base_forms
      end
    end
  end

  def short?
    canonical.length < 4
  end

  def self.normalize_marker_boundaries(text)
    punctuation = "#{QUOTE_CHARACTERS}()[]."
    boundaries = text.to_s.gsub(/[^\p{L}\p{N}\p{M}]/) { |char| punctuation.include?(char) ? char : " " }
    fold_decimal_digits(boundaries)
  end

  def self.fold(text)
    normalize_decimal_digits(text).delete("\u200D").tr("ёЁ", "еЕ").gsub(/[^\x00-\x7F]/) { |char|
      transliterated = ActiveSupport::Inflector.transliterate(char)
      transliterated == "?" ? char : transliterated
    }.downcase(:fold)
  end

  def self.normalize_decimal_digits(text)
    fold_decimal_digits(text.to_s.tr("´", "'").unicode_normalize(:nfkc))
  end

  def self.quote_character?(character)
    QUOTE_CHARACTERS.include?(character)
  end

  def self.ends_with_intra_word_apostrophe?(text)
    text.to_s.delete("\u200D").match?(/[\p{L}\p{N}\p{M}]#{APOSTROPHE_RUN_PATTERN}\z/)
  end

  def self.fold_decimal_digits(text)
    text.gsub(/\p{Nd}/) { |char| ascii_decimal_digit(char) || char }
  end

  def self.ascii_decimal_digit(char)
    ordinal = char.ord
    DECIMAL_DIGIT_ZERO.each do |zero|
      offset = ordinal - zero
      return offset.to_s if offset.between?(0, 9)
    end
    nil
  end
  private_class_method :fold_decimal_digits, :ascii_decimal_digit

  private

  def apostrophe_forms
    return [] unless @text.match?(APOSTROPHE_PATTERN)

    [ number_tokens(tokenize(without_quotes(@text.gsub(APOSTROPHE_PATTERN, " ")))) ]
  end

  def apostrophe_phrase_form
    return nil unless @text.match?(APOSTROPHE_PATTERN)

    segments = @text.delete("\"\u200D").split(APOSTROPHE_RUN_PATTERN, -1)
    tokens = []
    boundaries = Set[0]
    previous_ended_with_word = false

    segments.each do |segment|
      folded = self.class.fold(segment)
      first_match_begin = nil
      last_match_end = nil
      raw_tokens = []
      folded.scan(WORD_PATTERN) do
        match = Regexp.last_match
        first_match_begin ||= match.begin(0)
        last_match_end = match.end(0)
        raw_tokens << match[0]
      end

      starts_with_word = first_match_begin == 0
      ends_with_word = !folded.empty? && last_match_end == folded.length

      boundaries.delete(tokens.length) if previous_ended_with_word && starts_with_word

      number_token_list(raw_tokens).each do |token|
        tokens << token
        boundaries << tokens.length
      end

      previous_ended_with_word = ends_with_word
    end

    return nil if tokens.empty?

    PhraseForm.new(tokens: tokens, boundaries: boundaries)
  end

  def without_quotes(text)
    text.delete(QUOTE_CHARACTERS)
  end

  def tokenize(text)
    self.class.fold(text).scan(WORD_PATTERN).join(" ")
  end

  def punctuationless(text)
    folded = self.class.fold(text).gsub(/(?<![\p{L}\p{N}\p{M}])\p{M}+/, "")
    folded.gsub(/[^\p{L}\p{N}\p{M}\s]/, "").squish
  end

  def number_tokens(text)
    number_token_list(text.split).join(" ")
  end

  def number_token_list(tokens)
    tokens.map { |token| ROMAN_NUMBER_TOKENS.fetch(token.upcase, token) }
  end
end
