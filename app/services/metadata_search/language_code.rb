# frozen_string_literal: true

module MetadataSearch
  class LanguageCode
    ISO_639_2 = {
      "ara" => "ar",
      "bul" => "bg",
      "ces" => "cs", "cze" => "cs",
      "dan" => "da",
      "deu" => "de", "ger" => "de",
      "ell" => "el", "gre" => "el",
      "eng" => "en",
      "fin" => "fi",
      "fra" => "fr", "fre" => "fr",
      "heb" => "he",
      "hin" => "hi",
      "hun" => "hu",
      "ita" => "it",
      "jpn" => "ja",
      "kor" => "ko",
      "nld" => "nl", "dut" => "nl",
      "nor" => "no",
      "pol" => "pl",
      "por" => "pt",
      "ron" => "ro", "rum" => "ro",
      "rus" => "ru",
      "spa" => "es",
      "swe" => "sv",
      "tha" => "th",
      "tur" => "tr",
      "ukr" => "uk",
      "vie" => "vi",
      "zho" => "zh", "chi" => "zh"
    }.freeze

    def self.normalize(value)
      code = value.to_s.strip.downcase.split(/[-_]/).first
      return ISO_639_2[code] if ISO_639_2.key?(code)

      code if code&.match?(/\A[a-z]{2}\z/)
    end
  end
end
