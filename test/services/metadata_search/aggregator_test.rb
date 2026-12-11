# frozen_string_literal: true

require "test_helper"

module MetadataSearch
  class AggregatorTest < ActiveSupport::TestCase
    test "merges results with shared isbn even when provider titles vary" do
      results = Aggregator.call([
        provider_result(source: "openlibrary", source_id: "OL123W", title: "The Hobbit", isbn_13: "9780547928227"),
        provider_result(source: "google_books", source_id: "gb123", title: "The Hobbit: Or There and Back Again", isbn_13: "9780547928227")
      ], priority: %w[openlibrary google_books])

      assert_equal 1, results.size
      candidate = results.first
      assert_equal "isbn:9780547928227", candidate.canonical_key
      assert_equal "openlibrary:OL123W", candidate.work_id
      assert_equal %w[openlibrary google_books], candidate.sources.map { |source| source[:source] }
      assert_equal 100, candidate.confidence
    end

    test "merges results with normalized title author and close year when isbn is missing" do
      results = Aggregator.call([
        provider_result(source: "openlibrary", source_id: "OL123W", title: "Dune!", author: "Frank Herbert", year: 1965),
        provider_result(source: "google_books", source_id: "gb123", title: "Dune", author: "Frank Herbert", year: 1966)
      ], priority: %w[openlibrary google_books])

      assert_equal 1, results.size
      assert_equal "openlibrary:OL123W", results.first.canonical_key
      assert_equal 90, results.first.confidence
    end

    test "keeps same title and author separate when isbn conflicts" do
      results = Aggregator.call([
        provider_result(source: "google_books", source_id: "paperback", title: "Dune", isbn_13: "9780441172719"),
        provider_result(source: "google_books", source_id: "hardcover", title: "Dune", isbn_13: "9780593099322")
      ], priority: %w[google_books])

      assert_equal 2, results.size
      assert_equal %w[google_books:paperback google_books:hardcover], results.map(&:work_id)
    end

    test "keeps same title and author separate when years are far apart" do
      results = Aggregator.call([
        provider_result(source: "openlibrary", source_id: "OL1937W", title: "The Hobbit", author: "J.R.R. Tolkien", year: 1937),
        provider_result(source: "google_books", source_id: "gb2020", title: "The Hobbit", author: "J.R.R. Tolkien", year: 2020)
      ], priority: %w[openlibrary google_books])

      assert_equal 2, results.size
    end

    test "equivalent isbn-10 and isbn-13 editions merge in any input order" do
      editions = [
        provider_result(source: "google_books", source_id: "ten", isbn_10: "0-547-92822-x"),
        provider_result(source: "openlibrary", source_id: "both", isbn_10: "054792822X", isbn_13: "9780547928227"),
        provider_result(source: "google_books", source_id: "thirteen", isbn_13: "9780547928227")
      ]

      editions.permutation.each do |ordered|
        candidates = Aggregator.call(ordered)
        assert_equal 1, candidates.size
        assert_equal 3, candidates.first.sources.size
      end
      assert_equal 1, Aggregator.call([ editions.first, editions.last ]).size
    end

    test "invalid isbn-10 check digits do not acquire a matching isbn-13 identity" do
      candidates = Aggregator.call([
        provider_result(source: "google_books", source_id: "invalid", isbn_10: "0547928220"),
        provider_result(source: "openlibrary", source_id: "valid", isbn_13: "9780547928227")
      ])

      assert_equal 2, candidates.size
    end

    test "an isbn-less result cannot bridge conflicting editions in any input order" do
      editions = [
        provider_result(source: "google_books", source_id: "paperback", isbn_13: "9780441172719"),
        provider_result(source: "openlibrary", source_id: "unknown"),
        provider_result(source: "google_books", source_id: "hardcover", isbn_13: "9780593099322")
      ]

      editions.permutation.each do |ordered|
        candidates = Aggregator.call(ordered)
        assert_equal 2, candidates.size
        candidates.each do |candidate|
          ids = candidate.sources.map { |source| source[:source_id] }
          refute ids.include?("paperback") && ids.include?("hardcover")
        end
      end
    end

    test "keeps strongly classified books and graphics separate even when identity fields match" do
      results = Aggregator.call([
        provider_result(source: "hardcover", source_id: "book", title: "Dune", author: "Frank Herbert", year: 1965,
          content_kind: "book", classification_confidence: 90),
        provider_result(source: "comic_vine", source_id: "comic", title: "Dune", author: "Frank Herbert", year: 1965,
          content_kind: "graphic", classification_confidence: 100)
      ], priority: %w[hardcover comic_vine])

      assert_equal 2, results.size
      assert_equal %w[book graphic], results.map(&:content_kind)
    end

    test "logs a private strong classification mismatch diagnostic" do
      title = "Private Classification Title"
      author = "Private Classification Author"

      payload = capture_disagreement_payloads do
        Aggregator.call([
          provider_result(source: "hardcover", source_id: "book-1", title: title, author: author, year: 1965,
            content_kind: "book", classification_confidence: 90),
          provider_result(source: "comic_vine", source_id: "comic-1", title: title, author: author, year: 1965,
            content_kind: "graphic", classification_confidence: 100)
        ])
      end.fetch(0)

      assert_equal "metadata_search.provider_disagreement", payload["event"]
      assert_equal "strong_classification_mismatch", payload["reason"]
      assert_equal %w[event providers reason], payload.keys.sort
      assert_equal [ "hardcover", "comic_vine" ], payload.fetch("providers").pluck("source")
      assert_equal [ "book", "graphic" ], payload.fetch("providers").pluck("content_kind")
      assert_equal [ 90, 100 ], payload.fetch("providers").pluck("classification_confidence")
      assert_equal [ "work", "work" ], payload.fetch("providers").pluck("resource_kind")
      assert_not_includes JSON.generate(payload), title
      assert_not_includes JSON.generate(payload), author
      assert_not_includes JSON.generate(payload), "query"
    end

    test "logs ISBN and publication year disagreement reasons for matching provider records" do
      payloads = capture_disagreement_payloads do
        Aggregator.call([
          provider_result(source: "openlibrary", source_id: "isbn-left", title: "ISBN Conflict", author: "Author", year: 2000,
            isbn_13: "9780441172719"),
          provider_result(source: "google_books", source_id: "isbn-right", title: "ISBN Conflict", author: "Author", year: 2000,
            isbn_13: "9780593099322"),
          provider_result(source: "hardcover", source_id: "year-left", title: "Year Conflict", author: "Author", year: 1990),
          provider_result(source: "comic_vine", source_id: "year-right", title: "Year Conflict", author: "Author", year: 2020)
        ])
      end

      assert_equal %w[conflicting_isbns conflicting_publication_years], payloads.pluck("reason").sort

      isbn_payload = payloads.find { |payload| payload["reason"] == "conflicting_isbns" }
      assert_equal [ "9780441172719", "9780593099322" ], isbn_payload.fetch("providers").pluck("isbn_13")

      year_payload = payloads.find { |payload| payload["reason"] == "conflicting_publication_years" }
      assert_equal [ 1990, 2020 ], year_payload.fetch("providers").pluck("year")
    end

    test "deduplicates disagreement diagnostics by reason and provider pair" do
      payloads = capture_disagreement_payloads do
        Aggregator.call([
          provider_result(source: "openlibrary", source_id: "first-left", title: "First Conflict", author: "Author", isbn_13: "9780441172719"),
          provider_result(source: "google_books", source_id: "first-right", title: "First Conflict", author: "Author", isbn_13: "9780593099322"),
          provider_result(source: "openlibrary", source_id: "second-left", title: "Second Conflict", author: "Author", isbn_13: "9780061120084"),
          provider_result(source: "google_books", source_id: "second-right", title: "Second Conflict", author: "Author", isbn_13: "9780743273565")
        ])
      end

      assert_equal 1, payloads.size
      assert_equal "conflicting_isbns", payloads.first["reason"]
    end

    test "logs disagreements only when records have comparable identity evidence" do
      shared_isbn_payloads = capture_disagreement_payloads do
        Aggregator.call([
          provider_result(source: "openlibrary", source_id: "shared-book", title: "Book Title", author: "Book Author",
            isbn_13: "9780441172719", content_kind: "book", classification_confidence: 90),
          provider_result(source: "comic_vine", source_id: "shared-graphic", title: "Graphic Title", author: "Graphic Author",
            isbn_13: "9780441172719", content_kind: "graphic", classification_confidence: 100)
        ])
      end
      conflicting_isbn_payloads = capture_disagreement_payloads do
        Aggregator.call([
          provider_result(source: "openlibrary", source_id: "conflicting-book", title: "Shared Title", author: "Shared Author",
            isbn_13: "9780441172719", content_kind: "book", classification_confidence: 90),
          provider_result(source: "comic_vine", source_id: "conflicting-graphic", title: "Shared Title", author: "Shared Author",
            isbn_13: "9780593099322", content_kind: "graphic", classification_confidence: 100)
        ])
      end
      incomparable_payloads = capture_disagreement_payloads do
        Aggregator.call([
          provider_result(source: "hardcover", source_id: "series", resource_kind: "series",
            content_kind: "book", classification_confidence: 90),
          provider_result(source: "comic_vine", source_id: "work", resource_kind: "work",
            content_kind: "graphic", classification_confidence: 100),
          provider_result(source: "openlibrary", source_id: "missing-year", title: "Missing Year", author: "Author", year: nil),
          provider_result(source: "google_books", source_id: "known-year", title: "Missing Year", author: "Author", year: 2024)
        ])
      end

      assert_equal [ "strong_classification_mismatch" ], shared_isbn_payloads.pluck("reason")
      assert_equal [ "conflicting_isbns" ], conflicting_isbn_payloads.pluck("reason")
      assert_empty incomparable_payloads
    end

    test "merges a low confidence default classification with strong graphic evidence" do
      results = Aggregator.call([
        provider_result(source: "openlibrary", source_id: "OL123W", content_kind: "book", classification_confidence: 10),
        provider_result(source: "google_books", source_id: "gb123", content_kind: "graphic", classification_confidence: 90)
      ], priority: %w[openlibrary google_books])

      assert_equal 1, results.size
      assert_equal "graphic", results.first.content_kind
      assert_equal 90, results.first.classification_confidence
      assert_equal [ "comicbook" ], results.first.available_book_types
    end

    test "checks classification conflicts against every member of a transitive cluster" do
      results = Aggregator.call([
        provider_result(source: "hardcover", source_id: "strong-book", content_kind: "book", classification_confidence: 90),
        provider_result(source: "openlibrary", source_id: "weak-graphic", content_kind: "graphic", classification_confidence: 10),
        provider_result(source: "comic_vine", source_id: "strong-graphic", content_kind: "graphic", classification_confidence: 100)
      ], priority: %w[hardcover openlibrary comic_vine])

      assert_equal 2, results.size
      book_candidate = results.find { |candidate| candidate.content_kind == "book" }
      graphic_candidate = results.find(&:graphic?)
      assert_equal %w[hardcover openlibrary], book_candidate.sources.map { |source| source[:source] }
      assert_equal [ "comic_vine" ], graphic_candidate.sources.map { |source| source[:source] }
    end

    test "unions provider classification metadata without blanks or duplicates" do
      candidate = Aggregator.call([
        provider_result(
          source: "openlibrary",
          source_id: "OL123W",
          categories: [ "Fiction", "" ],
          subjects: [ "Comics" ]
        ),
        provider_result(
          source: "google_books",
          source_id: "gb123",
          categories: [ "Fiction", "Graphic novels" ],
          subjects: [ nil, "Manga" ]
        )
      ]).first

      assert_equal [ "Fiction", "Graphic novels" ], candidate.categories
      assert_equal [ "Comics", "Manga" ], candidate.subjects
    end

    test "records requested kind when it supplies the aggregate fallback" do
      result = Aggregator.call([
        provider_result(source: "openlibrary", source_id: "OL123W")
      ], requested_content_kind: "comic").first

      assert_equal "graphic", result.content_kind
      assert_includes result.classification_evidence, "requested_kind:graphic"
    end

    test "keeps series and work resources separate" do
      results = Aggregator.call([
        provider_result(source: "comic_vine", source_id: "4050-1", resource_kind: "series"),
        provider_result(source: "openlibrary", source_id: "OL123W", resource_kind: "work")
      ])

      assert_equal 2, results.size
    end

    test "uses provider priority for primary source and first-present fields" do
      results = Aggregator.call([
        provider_result(source: "google_books", source_id: "gb123", description: "Google description", cover_url: "https://google.example/cover.jpg", has_ebook: true),
        provider_result(source: "openlibrary", source_id: "OL123W", description: nil, cover_url: nil, has_ebook: nil)
      ], priority: %w[openlibrary google_books])

      candidate = results.first
      assert_equal "openlibrary", candidate.source
      assert_equal "Google description", candidate.description
      assert_equal "https://google.example/cover.jpg", candidate.cover_url
      assert_equal true, candidate.has_ebook
      assert_equal 1, candidate.editions.size
    end

    test "merges transitive title author and year matches across provider chain" do
      results = Aggregator.call([
        provider_result(source: "openlibrary", source_id: "OL_A", title: "Dune", author: "Frank Herbert", year: 1965),
        provider_result(source: "google_books", source_id: "GB_B", title: "Dune", author: "Frank Herbert", year: 1966),
        provider_result(source: "hardcover", source_id: "HC_C", title: "Dune", author: "Frank Herbert", year: 1965)
      ], priority: %w[openlibrary google_books hardcover])

      assert_equal 1, results.size
      assert_equal 3, results.first.sources.size
    end

    test "keeps same title separate when author metadata is missing" do
      results = Aggregator.call([
        provider_result(source: "openlibrary", source_id: "OL_A", title: "Shared Title", author: nil, year: 2020),
        provider_result(source: "google_books", source_id: "GB_B", title: "Shared Title", author: nil, year: 2020)
      ], priority: %w[openlibrary google_books])

      assert_equal 2, results.size
    end

    test "merges a DNB edition into the Hardcover book that lists its ISBN" do
      hardcover = provider_result(source: "hardcover", source_id: "hc1", title: "The Philosopher's Stone", isbns: [ "0747532699", "978-3-551-55167-2" ])
      dnb = provider_result(source: "dnb", source_id: "958577617", title: "Der Stein der Weisen", year: 1998, isbn_13: "9783551551672", language: "de")

      [ [ hardcover, dnb ], [ dnb, hardcover ] ].each do |results|
        candidate = Aggregator.call(results, priority: %w[hardcover dnb]).sole

        assert_equal %w[hardcover dnb], candidate.sources.map { |source| source[:source] }
        assert_equal "The Philosopher's Stone", candidate.title
        assert_equal "isbn:9783551551672", candidate.canonical_key
        assert_equal 100, candidate.confidence
        assert_equal "de", candidate.language
      end
    end

    test "a listed ISBN-10 identifies the same edition as its ISBN-13" do
      results = [
        provider_result(source: "hardcover", source_id: "hc1", title: "One", isbns: [ "3551551677" ]),
        provider_result(source: "dnb", source_id: "958577617", title: "Two", isbn_13: "9783551551672")
      ]

      assert_equal 1, Aggregator.call(results).size
    end

    test "an unlisted ISBN does not block a title and author match" do
      results = [
        provider_result(source: "hardcover", source_id: "hc1", isbns: [ "9780547928227" ]),
        provider_result(source: "dnb", source_id: "958577617", isbn_13: "9783551551672")
      ]

      assert_equal 1, Aggregator.call(results).size
    end

    test "a listed ISBN does not join two conflicting editions" do
      results = [
        provider_result(source: "hardcover", source_id: "hc1", isbns: %w[9783551551672 9783551318688]),
        provider_result(source: "dnb", source_id: "one", title: "Erste", isbn_13: "9783551551672"),
        provider_result(source: "dnb", source_id: "two", title: "Zweite", isbn_13: "9783551318688")
      ]

      assert_equal [ %w[hardcover dnb], %w[dnb] ], Aggregator.call(results, priority: %w[hardcover dnb]).map { |candidate|
        candidate.sources.map { |source| source[:source] }
      }
    end

    test "an ISBN shared with DNB and a title shared with DNB form one group in any input order" do
      google = provider_result(source: "google_books", source_id: "gb-de", title: "Der Stein der Weisen")
      hardcover = provider_result(source: "hardcover", source_id: "hc1", title: "The Philosopher's Stone", isbns: [ "9783551551672" ])
      dnb = provider_result(source: "dnb", source_id: "958577617", title: "Der Stein der Weisen", isbn_13: "9783551551672")

      [ google, hardcover, dnb ].permutation.each do |results|
        candidate = Aggregator.call(results, priority: results.map(&:source)).sole

        assert_equal results.map(&:source), candidate.sources.pluck(:source)
        assert_equal "isbn:9783551551672", candidate.canonical_key
      end
    end

    test "a work joins the DNB edition whose ISBN it lists rather than another edition of the same title" do
      work = provider_result(source: "openlibrary", source_id: "OL82563W", year: 1998, isbns: [ "9783551318688" ])
      other = provider_result(source: "dnb", source_id: "958577617", year: 1998, isbn_13: "9783551551672")
      listed = provider_result(source: "dnb", source_id: "1111111111", year: 1999, isbn_13: "9783551318688")

      [ work, other, listed ].permutation.each do |results|
        groups = Aggregator.call(results).map { |candidate| candidate.sources.pluck(:source_id).sort }

        assert_equal [ %w[1111111111 OL82563W], %w[958577617] ], groups.sort
      end
    end

    test "an ISBN shared with DNB does not join different kinds of resource or content" do
      dnb = provider_result(source: "dnb", source_id: "958577617", title: "Erste", isbn_13: "9783551551672",
        content_kind: "book", classification_confidence: 90)
      series = provider_result(source: "hardcover", source_id: "hc1", title: "Zweite", isbns: [ "9783551551672" ], resource_kind: "series")
      comic = provider_result(source: "openlibrary", source_id: "OL1W", title: "Dritte", isbns: [ "9783551551672" ],
        content_kind: "graphic", classification_confidence: 100)

      assert_equal 3, Aggregator.call([ dnb, series, comic ]).size
    end

    test "an ISBN shared with DNB does not join a group holding a conflicting edition" do
      results = [
        provider_result(source: "dnb", source_id: "958577617", title: "Der Stein der Weisen", isbn_13: "9783551551672"),
        provider_result(source: "hardcover", source_id: "hc1", title: "The Philosopher's Stone", isbns: %w[9783551551672 9783551318688]),
        provider_result(source: "dnb", source_id: "1111111111", title: "Harry Potter 1", isbn_13: "9783551318688")
      ]

      results.permutation.each do |ordered|
        assert_equal [ 1, 2 ], Aggregator.call(ordered).map { |candidate| candidate.sources.size }.sort
      end
    end

    test "editions from other providers keep joining the first group they match" do
      hardcover = provider_result(source: "hardcover", source_id: "hc1", title: "Der Stein der Weisen")
      variant = provider_result(source: "google_books", source_id: "gb-long", title: "Der Stein der Weisen: Roman",
        isbn_13: "9783551551672", has_ebook: true)
      exact = provider_result(source: "google_books", source_id: "gb-short", title: "Der Stein der Weisen",
        isbn_13: "9783551551672", has_ebook: true)

      candidates = Aggregator.call([ hardcover, variant, exact ], priority: %w[hardcover google_books])

      assert_equal [ %w[hc1 gb-short], %w[gb-long] ], candidates.map { |candidate| candidate.sources.pluck(:source_id) }
      assert_equal "isbn:9783551551672", candidates.first.canonical_key
      assert_equal true, candidates.first.has_ebook
    end

    test "a title match does not override a conflicting ISBN within a group" do
      results = [
        provider_result(source: "google_books", source_id: "gb-de", title: "Der Stein der Weisen"),
        provider_result(source: "hardcover", source_id: "hc1", title: "The Philosopher's Stone", isbns: %w[9783551551672 9780747532699]),
        provider_result(source: "google_books", source_id: "gb-en", title: "The Philosopher's Stone", isbn_13: "9780747532699"),
        provider_result(source: "dnb", source_id: "958577617", title: "Der Stein der Weisen", isbn_13: "9783551551672")
      ]

      assert_equal [ %w[google_books:gb-de hardcover:hc1 dnb:958577617], %w[google_books:gb-en] ],
        Aggregator.call(results).map { |candidate| candidate.sources.pluck(:work_id) }
    end

    test "ISBNs listed for a work do not join providers other than DNB" do
      google = provider_result(source: "google_books", source_id: "gb-de", title: "Der Stein der Weisen", isbn_13: "9783551551672")

      %w[hardcover openlibrary].each do |source|
        work = provider_result(source: source, source_id: "1", title: "The Philosopher's Stone", isbns: [ "9783551551672" ])

        [ [ work, google ], [ google, work ] ].each do |results|
          assert_equal results.map(&:title), Aggregator.call(results, priority: [ source, "google_books" ]).map(&:title)
        end
      end

      works = [
        provider_result(source: "hardcover", source_id: "1", title: "The Philosopher's Stone", isbns: [ "9783551551672" ]),
        provider_result(source: "openlibrary", source_id: "2", title: "The Sorcerer's Stone", isbns: [ "9783551551672" ])
      ]
      assert_equal 2, Aggregator.call(works).size
    end

    test "a preferred language leads a merged result ahead of provider priority" do
      results = [
        provider_result(source: "hardcover", source_id: "hc1", title: "The Philosopher's Stone", isbns: [ "9783551551672" ]),
        provider_result(source: "dnb", source_id: "958577617", title: "Der Stein der Weisen", isbn_13: "9783551551672", language: "de")
      ]

      candidate = Aggregator.call(results, priority: %w[hardcover dnb], preferred_language: "de").sole

      assert_equal "Der Stein der Weisen", candidate.title
      assert_equal "dnb:958577617", candidate.work_id
      assert_equal "The Philosopher's Stone", Aggregator.call(results, priority: %w[hardcover dnb], preferred_language: "fr").sole.title
    end

    test "returns false availability only when a provider explicitly reports false" do
      candidate = Aggregator.call([
        provider_result(source: "openlibrary", source_id: "OL123W", has_ebook: nil),
        provider_result(source: "google_books", source_id: "gb123", has_ebook: false)
      ], priority: %w[openlibrary google_books]).first

      assert_equal false, candidate.has_ebook
      assert_nil candidate.has_audiobook
    end

    test "delegates requestable formats to request option policy" do
      received_kinds = []
      policy = lambda do |content_kind|
        received_kinds << content_kind
        [ "policy-format" ]
      end

      RequestOptionPolicy.stub(:book_types_for, policy) do
        candidate = Aggregator.call([
          provider_result(source: "hardcover", source_id: "hc123", has_audiobook: false, has_ebook: true,
            content_kind: "manga", available_book_types: [ "ebook" ]),
          provider_result(source: "openlibrary", source_id: "OL123W", content_kind: "comic")
        ], priority: %w[hardcover openlibrary]).first

        assert_equal [ "policy-format" ], candidate.available_book_types
        assert_equal [ "graphic" ], received_kinds
        assert_equal true, candidate.has_ebook
        assert_equal false, candidate.has_audiobook
      end
    end

    private

    def capture_disagreement_payloads
      messages = []

      Rails.logger.stub(:info, ->(message) { messages << message }) { yield }

      messages.map { |message| JSON.parse(message) }
    end

    def provider_result(source:, source_id:, title: "The Hobbit", author: "J.R.R. Tolkien", year: 1937,
      description: nil, cover_url: nil, isbn_10: nil, isbn_13: nil, has_ebook: nil, has_audiobook: nil,
      content_kind: "book", available_book_types: nil, resource_kind: "work", classification_confidence: 10,
      categories: [], subjects: [], isbns: [], language: nil)
      ProviderResult.new(
        source: source,
        source_id: source_id,
        title: title,
        author: author,
        year: year,
        description: description,
        cover_url: cover_url,
        isbn_10: isbn_10,
        isbn_13: isbn_13,
        isbns: isbns,
        publisher: nil,
        page_count: nil,
        language: language,
        series_name: nil,
        series_position: nil,
        has_ebook: has_ebook,
        has_audiobook: has_audiobook,
        source_url: "https://example.test/#{source_id}",
        raw_payload: nil,
        content_kind: content_kind,
        available_book_types: available_book_types,
        resource_kind: resource_kind,
        classification_confidence: classification_confidence,
        categories: categories,
        subjects: subjects
      )
    end
  end
end
