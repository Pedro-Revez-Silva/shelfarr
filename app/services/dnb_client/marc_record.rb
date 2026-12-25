# frozen_string_literal: true

class DnbClient
  class MarcRecord
    NON_SORTING_MARKS = "\u0098\u009C"
    TRAILING_PUNCTUATION = %r{[\s/:;,=\p{Pd}]+\z}
    YEAR_PATTERN = /(?<!\d)(?:1[4-9]\d{2}|20\d{2})(?!\d)/
    PART_OR_SERIAL_LEVELS = %w[a b i s].freeze
    BOOK_CONTENT_TYPES = %w[txt spw sti].freeze
    AUTHOR_RELATOR_PATTERN = /\A(?:Verfasser|Autor|Author)/i
    SPOKEN_WORD_PATTERN = /gesprochenes Wort/i
    AUDIOBOOK_PATTERN = /Hörbuch/i
    EBOOK_PATTERN = /Online-Ressource|E-Book/i
    BLURB_SUBTITLE_PATTERN = /\A[»«„“"]/
    FORM_SUBTITLE_PATTERN = /\A(?:(?:ein|historischer)\s+)?(?:roman|kriminalroman|krimi|thriller|psychothriller|erzählung(?:en)?|novelle)\s*(?:\z|[-–|.,:;(\[])/i

    def initialize(node)
      @node = node
      @datafields = node.xpath("marc:datafield", NAMESPACES).group_by { |field| field["tag"] }
    end

    def book?
      return false if PART_OR_SERIAL_LEVELS.include?(leader[7])

      content_types = values("336", "b")
      content_types.empty? || content_types.intersect?(BOOK_CONTENT_TYPES)
    end

    def edition
      return unless MetadataSources::DNB_BOOK_ID_PATTERN.match?(id) && title.present?

      Edition.new(
        id: id,
        title: title,
        author: author,
        description: values("520", "a").first,
        release_year: release_year,
        publisher: publisher,
        isbn_10: isbn_10,
        isbn_13: isbn_13,
        language: language,
        series_name: series[:name],
        series_position: series[:position],
        subjects: %w[650 655 689].flat_map { |tag| values(tag, "a") }.uniq,
        has_audiobook: audiobook?,
        has_ebook: ebook?,
        cover_url: cover_url
      )
    end

    private

    def id
      @id ||= controlfield("001").strip
    end

    def title
      @title ||= begin
        main, number, part, subtitle = %w[a n p b].map { |code| trimmed_value("245", code) }
        subtitle = nil if subtitle&.match?(Regexp.union(FORM_SUBTITLE_PATTERN, BLURB_SUBTITLE_PATTERN))
        subtitle = subtitle&.split(" | ")&.first
        section = [ number, part ].compact.join(": ").presence

        [ [ main, section ].compact.join(", "), subtitle ].compact.join(": ") if main
      end
    end

    def author
      field = datafields("100").first || datafields("700").find { |candidate| author_entry?(candidate) }
      return unless field

      name = subfields(field, "a").first&.sub(TRAILING_PUNCTUATION, "").presence
      return name if name.nil? || field["ind1"] == "0"

      family, given, *suffixes = name.split(/\s*,\s*/).reject { |part| part.match?(/\d/) }
      [ given, family, *suffixes ].compact.join(" ").presence
    end

    def author_entry?(field)
      return false if subfields(field, "t").any?

      subfields(field, "4").include?("aut") ||
        subfields(field, "e").any? { |relator| relator.match?(AUTHOR_RELATOR_PATTERN) }
    end

    def publisher
      publication_values("b").first&.sub(TRAILING_PUNCTUATION, "").presence
    end

    def release_year
      dates = publication_values("c") << controlfield("008")[7, 4].to_s
      dates.filter_map { |date| date[YEAR_PATTERN] }.first&.to_i
    end

    def publication_values(code)
      published, other = datafields("264").partition { |field| field["ind2"] == "1" }
      (published + other + datafields("260")).flat_map { |field| subfields(field, code) }
    end

    def isbn_10
      isbns.find { |isbn| isbn.length == 10 }
    end

    def isbn_13
      isbns.find { |isbn| isbn.length == 13 }
    end

    def isbns
      @isbns ||= values("020", "a").filter_map do |value|
        value.upcase.gsub(/[\s\p{Pd}]/, "")[/\A(?:97[89]\d{10}|\d{9}[\dX])(?![\dX])/]
      end
    end

    def language
      [ *values("041", "a"), controlfield("008")[35, 3] ].filter_map do |code|
        MetadataSearch::LanguageCode.normalize(code)
      end.first
    end

    def series
      @series ||= series_entries.find { |entry| entry[:name] } || {}
    end

    def series_entries
      [ [ "800", %w[t] ], [ "490", %w[a] ], [ "830", %w[t a] ] ].flat_map do |tag, name_codes|
        datafields(tag).map do |field|
          name = name_codes.flat_map { |code| subfields(field, code) }.first
          position = subfields(field, "v").first&.slice(/\d+(?:[.,]\d+)?/)
          { name: name&.sub(TRAILING_PUNCTUATION, "").presence, position: position&.tr(",", ".") }
        end
      end
    end

    def audiobook?
      values("336", "b").include?("spw") ||
        values("336", "a").any? { |type| type.match?(SPOKEN_WORD_PATTERN) } ||
        values("655", "a").any? { |genre| genre.match?(AUDIOBOOK_PATTERN) }
    end

    def ebook?
      return false if audiobook?

      values("337", "b").include?("c") ||
        values("338", "b").include?("cr") ||
        %w[300 338 655].any? { |tag| values(tag, "a").any? { |value| value.match?(EBOOK_PATTERN) } }
    end

    def cover_url
      isbn = isbn_13 || isbn_10
      "#{COVERS_URL}?isbn=#{isbn}" if isbn
    end

    def leader
      @node.at_xpath("marc:leader", NAMESPACES)&.text.to_s
    end

    def controlfield(tag)
      @node.at_xpath("marc:controlfield[@tag='#{tag}']", NAMESPACES)&.text.to_s
    end

    def datafields(tag)
      @datafields.fetch(tag, [])
    end

    def values(tag, code)
      datafields(tag).flat_map { |field| subfields(field, code) }
    end

    def trimmed_value(tag, code)
      values(tag, code).first&.sub(TRAILING_PUNCTUATION, "").presence
    end

    def subfields(field, code)
      field.xpath("marc:subfield[@code='#{code}']", NAMESPACES).filter_map do |subfield|
        subfield.text.unicode_normalize(:nfc).delete(NON_SORTING_MARKS).squish.presence
      end
    end
  end
end
