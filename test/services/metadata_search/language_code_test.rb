# frozen_string_literal: true

require "test_helper"

module MetadataSearch
  class LanguageCodeTest < ActiveSupport::TestCase
    test "maps bibliographic and terminology codes to two letters" do
      {
        "ger" => "de", "deu" => "de", "eng" => "en", "fre" => "fr", "fra" => "fr", "spa" => "es", "ita" => "it",
        "por" => "pt", "dut" => "nl", "nld" => "nl", "pol" => "pl", "rus" => "ru", "jpn" => "ja", "zho" => "zh",
        "chi" => "zh", "swe" => "sv", "nor" => "no", "dan" => "da", "fin" => "fi", "tur" => "tr", "ukr" => "uk",
        "ces" => "cs", "cze" => "cs"
      }.each { |code, expected| assert_equal expected, LanguageCode.normalize(code) }
    end

    test "every mapped code is a language the request form offers" do
      assert_empty LanguageCode::ISO_639_2.values.uniq - ReleaseParserService.supported_language_codes
    end

    test "reduces regional and differently cased codes" do
      assert_equal "pt", LanguageCode.normalize("pt-BR")
      assert_equal "zh", LanguageCode.normalize("zh_Hant")
      assert_equal "de", LanguageCode.normalize(" GER ")
      assert_equal "ca", LanguageCode.normalize("ca")
    end

    test "returns nil for anything that names no language" do
      [ nil, "", "mul", "und", "zxx", "|||", "German", "-" ].each { |value| assert_nil LanguageCode.normalize(value) }
    end
  end
end
