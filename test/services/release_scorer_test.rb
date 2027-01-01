# frozen_string_literal: true

require "test_helper"

class ReleaseScorerTest < ActiveSupport::TestCase
  setup do
    @book = Book.create!(
      title: "The Name of the Wind",
      author: "Patrick Rothfuss",
      book_type: :audiobook
    )

    @user = users(:one)

    @request = Request.create!(
      book: @book,
      user: @user,
      status: :pending,
      language: "en"
    )

    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    SettingsService.set(:audiobook_prefer_single_file, false)
    SettingsService.set(:audiobook_prefer_higher_bitrate, false)
    _ = [ ReleaseScorer, SequenceMarker ]
  end

  test "scores high for exact title match with correct language" do
    search_result = @request.search_results.create!(
      guid: "test-1",
      title: "The Name of the Wind - Patrick Rothfuss - English Audiobook M4B",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, @request)

    assert result.total >= 80
    assert_includes result.detected_languages, "en"
    assert_equal :audiobook, result.detected_format
  end

  test "parses each release once while preserving its complete score" do
    search_result = @request.search_results.new(
      title: "The Name of the Wind - Patrick Rothfuss - English Audiobook M4B 128kbps",
      seeders: 50
    )
    expected = ReleaseScorer.score(search_result, @request)
    original_parse = ReleaseParserService.method(:parse)
    parsed_titles = []

    ReleaseParserService.stub(:parse, ->(title) { parsed_titles << title; original_parse.call(title) }) do
      assert_equal expected, ReleaseScorer.score(search_result, @request)
    end

    assert_equal [ search_result.title ], parsed_titles
  end

  test "scores low for wrong language" do
    search_result = @request.search_results.create!(
      guid: "test-2",
      title: "De Naam Van De Wind - Dutch Audiobook",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, @request)

    assert result.total < 70
    assert_includes result.detected_languages, "nl"
  end

  test "does not score an author named Dan as the wrong language" do
    book = Book.create!(
      title: "Hyperion",
      author: "Dan Simmons",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    result = ReleaseScorer.score(
      SearchResult.new(title: "Dan Simmons - Hyperion (epub)", seeders: 50),
      request
    )

    refute_includes result.detected_languages, "da"
    assert_equal 50, result.breakdown[:language]
  end

  test "scores neutral when no language detected" do
    search_result = @request.search_results.create!(
      guid: "test-3",
      title: "The Name of the Wind Audiobook M4B",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, @request)

    assert_empty result.detected_languages
    assert result.breakdown[:language] == 50
  end

  test "scores high for multi-language release" do
    search_result = @request.search_results.create!(
      guid: "test-4",
      title: "The Name of the Wind MULTI Audiobook",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, @request)

    assert result.breakdown[:language] == 100
  end

  test "scores format match correctly for audiobook" do
    search_result = @request.search_results.create!(
      guid: "test-5",
      title: "The Name of the Wind Unabridged M4B",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, @request)

    assert_equal :audiobook, result.detected_format
    assert result.breakdown[:format] == 100
  end

  test "scores format mismatch for ebook when audiobook requested" do
    search_result = @request.search_results.create!(
      guid: "test-6",
      title: "The Name of the Wind EPUB",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, @request)

    assert_equal :ebook, result.detected_format
    assert result.breakdown[:format] == 0
  end

  test "preferred audiobook format increases score" do
    SettingsService.set(:audiobook_preferred_formats, [ "m4b", "mp3" ])

    m4b_result = @request.search_results.create!(
      guid: "test-pref-m4b",
      title: "The Name of the Wind English Audiobook M4B",
      seeders: 25
    )
    mp3_result = @request.search_results.create!(
      guid: "test-pref-mp3",
      title: "The Name of the Wind English Audiobook MP3",
      seeders: 25
    )

    m4b_score = ReleaseScorer.score(m4b_result, @request)
    mp3_score = ReleaseScorer.score(mp3_result, @request)

    assert_operator m4b_score.total, :>, mp3_score.total
    assert_equal "m4b", m4b_score.breakdown[:extension]
    assert_equal "mp3", mp3_score.breakdown[:extension]
  end

  test "rejected audiobook format blocks auto selection" do
    SettingsService.set(:audiobook_rejected_formats, [ "mp3" ])

    search_result = @request.search_results.create!(
      guid: "test-rejected-format",
      title: "The Name of the Wind English Audiobook MP3",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, @request)

    refute result.breakdown[:auto_select_allowed]
    assert_operator result.breakdown[:preference_adjustment], :<=, -35
  end

  test "scores author presence correctly" do
    search_result = @request.search_results.create!(
      guid: "test-7",
      title: "The Name of the Wind - Patrick Rothfuss",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, @request)

    assert result.breakdown[:author] == 100
  end

  test "scores localized and original components of a combined title as aliases" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(
      title: "La Nena / The Girl",
      author: "Carmen Mola",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "es")

    localized = ReleaseScorer.score(
      SearchResult.new(title: "La Nena - Carmen Mola - Spanish EPUB", seeders: 50),
      request
    )
    original = ReleaseScorer.score(
      SearchResult.new(title: "The Girl - Carmen Mola - Spanish EPUB", seeders: 50),
      request
    )

    assert_equal 100, localized.breakdown[:title]
    assert_equal 100, original.breakdown[:title]
    assert_operator localized.total, :>=, 90
    assert_operator original.total, :>=, 90
    refute localized.breakdown[:auto_select_allowed]
    refute original.breakdown[:auto_select_allowed]

    combined = ReleaseScorer.score(
      SearchResult.new(title: "La Nena The Girl - Carmen Mola - Spanish EPUB", seeders: 50),
      request
    )
    assert combined.breakdown[:auto_select_allowed]
  end

  test "does not match a short combined-title alias inside another title" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "Eso / It", author: "Stephen King", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    unrelated = ReleaseScorer.score(
      SearchResult.new(title: "The Institute - Stephen King - English EPUB", seeders: 50),
      request
    )
    exact = ReleaseScorer.score(
      SearchResult.new(title: "It - Stephen King - English EPUB", seeders: 50),
      request
    )

    assert_operator unrelated.breakdown[:title], :<, 100
    assert_equal 100, exact.breakdown[:title]
    assert_operator unrelated.total, :<, SettingsService.get(:auto_select_confidence_threshold, default: 90)
    refute unrelated.breakdown[:auto_select_allowed]
    refute exact.breakdown[:auto_select_allowed]
  end

  test "scores partial author match for last name only" do
    search_result = @request.search_results.create!(
      guid: "test-8",
      title: "The Name of the Wind - Rothfuss Audiobook",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, @request)

    assert result.breakdown[:author] == 80
  end

  test "treats roman and arabic series numbers as equivalent in title matching" do
    book = Book.create!(
      title: "The Perfect Run III",
      author: "Maxime Durand",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    search_result = request.search_results.create!(
      guid: "perfect-run-3",
      title: "The Perfect Run 3 - Maxime Durand - English Audiobook M4B",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, request)

    assert_equal 100, result.breakdown[:title]
    assert result.total >= 80
  end

  test "treats arabic book numbers and roman release numbers as equivalent in title matching" do
    book = Book.create!(
      title: "The Perfect Run 3",
      author: "Maxime Durand",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    search_result = request.search_results.create!(
      guid: "perfect-run-iii",
      title: "The Perfect Run III - Maxime Durand - English Audiobook M4B",
      seeders: 50
    )

    result = ReleaseScorer.score(search_result, request)

    assert_equal 100, result.breakdown[:title]
  end

  test "scores dotted scene-style release titles the same as spaced exact matches" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])

    book = Book.create!(
      title: "Vielleicht bin ich nicht Gott. Chroniken einer Katze",
      author: "Stefania Gander",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "de")

    spaced = ReleaseScorer.score(
      SearchResult.new(title: "Stefania Gander - Vielleicht bin ich nicht Gott - Chroniken einer Katze", seeders: 50),
      request
    )
    dotted_with_separators = ReleaseScorer.score(
      SearchResult.new(title: "Stefania.Gander.-.Vielleicht.bin.ich.nicht.Gott.-.Chroniken.einer.Katze", seeders: 50),
      request
    )
    dotted = ReleaseScorer.score(
      SearchResult.new(title: "Stefania.Gander.Vielleicht.bin.ich.nicht.Gott.Chroniken.einer.Katze", seeders: 50),
      request
    )

    assert_equal 100, spaced.breakdown[:title]
    assert_equal 100, dotted_with_separators.breakdown[:title]
    assert_equal 100, dotted.breakdown[:title]
    assert_equal spaced.breakdown[:title], dotted_with_separators.breakdown[:title]
    assert_equal spaced.breakdown[:title], dotted.breakdown[:title]
  end

  test "transliterates non-ASCII title letters instead of deleting them" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])

    book = Book.create!(
      title: "Spaß in der Küche",
      author: "Jürgen Weiß",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "de")

    native = ReleaseScorer.score(
      SearchResult.new(title: "Spaß in der Küche - Jürgen Weiß", seeders: 50),
      request
    )
    ascii = ReleaseScorer.score(
      SearchResult.new(title: "Spass in der Kuche - Jurgen Weiss", seeders: 50),
      request
    )

    assert_equal 100, native.breakdown[:title]
    assert_equal 100, ascii.breakdown[:title]
    assert_equal native.breakdown[:title], ascii.breakdown[:title]
  end

  test "scores cyrillic titles and authors that do not fold to ASCII" do
    assert_equal "spass in der kuche", TitleKey.new("Spaß in der Küche").canonical
    assert_equal "рыцари сорока островов", TitleKey.new("Рыцари Сорока Островов").canonical
    assert_equal "сергей лукьяненко", TitleKey.new("Сергей Лукьяненко").canonical

    @book.update!(title: "Рыцари Сорока Островов", author: "Сергей Лукьяненко", book_type: :audiobook)
    @request.update!(language: "ru")

    verbatim = ReleaseScorer.score(
      @request.search_results.new(title: "Сергей Лукьяненко - Рыцари сорока островов MP3", seeders: 50),
      @request
    )

    assert_equal 100, verbatim.breakdown[:title], verbatim.breakdown.inspect
    assert_equal 100, verbatim.breakdown[:author], verbatim.breakdown.inspect

    tagged = ReleaseScorer.score(
      @request.search_results.new(
        title: "Сергей.Лукьяненко.-.Рыцари.сорока.островов.RU.M4B".unicode_normalize(:nfd),
        seeders: 50
      ),
      @request
    )

    assert_equal 100, tagged.breakdown[:title], tagged.breakdown.inspect
    assert_equal 100, tagged.breakdown[:author], tagged.breakdown.inspect
    assert tagged.high_confidence?, tagged.total
    assert tagged.breakdown[:auto_select_allowed]
  end

  test "does not auto-select an explicit volume of an unnumbered title" do
    @book.update!(title: "Рыцари Сорока Островов", author: "Сергей Лукьяненко", book_type: :audiobook)
    @request.update!(language: "ru")

    [
      "Сергей Лукьяненко - Рыцари Сорока Островов Том 2 [RUS] M4B",
      "Сергей Лукьяненко - Рыцари Сорока Островов Книга II [RUS] M4B",
      "Сергей Лукьяненко - Рыцари Сорока Островов Volume 2 [RUS] M4B",
      "Сергей Лукьяненко - Рыцари Сорока Островов [RUS] Том 2 M4B",
      "Сергей Лукьяненко - Рыцари Сорока Островов Том 1 [RUS] M4B",
      "Сергей Лукьяненко - Рыцари Сорока Островов Том 1 + Том 2 [RUS] M4B",
      "Сергей Лукьяненко - Рыцари Сорока Островов Том 1-2 [RUS] M4B"
    ].each do |release_title|
      score = ReleaseScorer.score(@request.search_results.new(title: release_title, seeders: 50), @request)

      assert_equal 0, score.breakdown[:title], "#{release_title} #{score.breakdown.inspect}"
      assert_not score.breakdown[:auto_select_allowed], release_title
      assert_not score.high_confidence?, "#{release_title} #{score.total}"
    end

    whole = ReleaseScorer.score(
      @request.search_results.new(title: "Сергей Лукьяненко - Рыцари Сорока Островов [RUS] M4B", seeders: 50),
      @request
    )

    assert_equal 100, whole.breakdown[:title], whole.breakdown.inspect
    assert whole.breakdown[:auto_select_allowed], whole.breakdown.inspect
  end

  test "does not auto-select a first or zero volume of an unnumbered latin title" do
    @book.update!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook)

    [
      "The Way of Kings Book 1 - Brandon Sanderson English M4B",
      "The Way of Kings Book 2 - Brandon Sanderson English M4B",
      "The Way of Kings Volume 0 - Brandon Sanderson English M4B"
    ].each do |release_title|
      score = ReleaseScorer.score(@request.search_results.new(title: release_title, seeders: 50), @request)

      assert_equal 0, score.breakdown[:title], "#{release_title} #{score.breakdown.inspect}"
      assert_not score.breakdown[:auto_select_allowed], release_title
    end

    series = ReleaseScorer.score(
      @request.search_results.new(
        title: "The Way of Kings (Stormlight Archive Book 1) - Brandon Sanderson English M4B",
        seeders: 50
      ),
      @request
    )

    assert_equal 100, series.breakdown[:title], series.breakdown.inspect
  end

  test "reads a one file audiobook qualifier as structure, not a sequel" do
    SettingsService.set(:audiobook_prefer_single_file, true)
    @book.update!(title: "Dune", author: "Frank Herbert", book_type: :audiobook)

    [
      "Dune 1 file - Frank Herbert - English M4B",
      "Dune 1-file - Frank Herbert - English M4B",
      "Dune 1file - Frank Herbert - English M4B"
    ].each do |release_title|
      score = ReleaseScorer.score(@request.search_results.new(title: release_title, seeders: 50), @request)

      assert_equal 100, score.breakdown[:title], "#{release_title} #{score.breakdown.inspect}"
      assert_equal :single_file, score.breakdown[:audiobook_structure], release_title
      assert score.breakdown[:auto_select_allowed], release_title
      assert score.high_confidence?, "#{release_title} #{score.total}"
    end
  end

  test "keeps a one file phrase outside audiobook releases" do
    @book.update!(title: "The Archive Incident", author: "Ada Lovelace", book_type: :ebook)

    score = ReleaseScorer.score(
      @request.search_results.new(title: "The Archive Incident 1 File - Ada Lovelace English EPUB", seeders: 50),
      @request
    )

    assert_equal 0, score.breakdown[:title], score.breakdown.inspect
    assert_not score.breakdown[:auto_select_allowed]
  end

  test "keeps a one file phrase that belongs to the title" do
    @book.update!(title: "Case 1 File", author: "Ada Lovelace", book_type: :audiobook)

    [
      "Case 1 File - Ada Lovelace English M4B",
      "Case 1 File [1 file] - Ada Lovelace English M4B"
    ].each do |release_title|
      score = ReleaseScorer.score(@request.search_results.new(title: release_title, seeders: 50), @request)

      assert_equal 100, score.breakdown[:title], "#{release_title} #{score.breakdown.inspect}"
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "matches cyrillic titles that differ only by yo and ye" do
    assert_equal TitleKey.new("Ёжик в тумане").canonical, TitleKey.new("Ежик в тумане").canonical
    assert_equal TitleKey.new("ребёнок").canonical, TitleKey.new("ребенок").canonical
    assert_equal TitleKey.new("ребёнок").canonical, TitleKey.new("ребе\u0308нок").canonical

    @book.update!(title: "Ёжик в тумане", author: "Сергей Козлов", book_type: :ebook)
    @request.update!(language: "ru")
    SettingsService.set(:ebook_approved_formats, [ "fb2" ])

    score = ReleaseScorer.score(
      @request.search_results.new(title: "Сергей Козлов - Ежик в тумане [FB2, RUS]", seeders: 50),
      @request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert score.breakdown[:auto_select_allowed]
  end

  test "leaves a numbered edition of an unnumbered title to manual review" do
    @book.update!(title: "Тайная опора", author: "Людмила Петрановская", book_type: :ebook)
    @request.update!(language: "ru")

    score = ReleaseScorer.score(
      @request.search_results.new(title: "Петрановская Л.В. - Тайная опора 2 изд. [PDF, RUS]", seeders: 50),
      @request
    )

    assert_equal 0, score.breakdown[:title], score.breakdown.inspect
    assert_not score.breakdown[:auto_select_allowed]
  end

  test "keeps Hindi vowels distinct in titles and author credits" do
    @book.update!(title: "काला", author: "मन्नू भंडारी")
    @request.update!(language: "hi")

    assert_equal "काला", TitleKey.new("काला").canonical
    assert_equal "काली", TitleKey.new("काली").canonical
    assert_empty TitleKey.new("\u0301").canonical

    other_book = ReleaseScorer.score(
      @request.search_results.new(title: "मन्नू भंडारी - काली [Hindi] M4B", seeders: 300), @request
    )
    exact = ReleaseScorer.score(
      @request.search_results.new(title: "मन्नू भंडारी - काला [Hindi] M4B", seeders: 300), @request
    )

    assert_operator other_book.breakdown[:title], :<, 100
    assert_not other_book.high_confidence?
    assert_equal 100, exact.breakdown[:title]
    assert_equal 100, exact.breakdown[:author]
  end

  test "keeps a bracketed year when it is the requested title" do
    @book.update!(title: "1984", author: "George Orwell")
    score = ReleaseScorer.score(
      @request.search_results.new(title: "George Orwell - [1984] [English] M4B", seeders: 50), @request
    )

    assert_equal 100, score.breakdown[:title]
  end

  test "a short title alias cannot veto an exact declared longer alias" do
    title = "The Incredible Adventures of the Reluctant Space Travelers"
    @book.update!(title: "#{title} / #{title} I", author: "Ada Lovelace")

    score = ReleaseScorer.score(
      @request.search_results.new(title: "Ada Lovelace - #{title} I [English] M4B", seeders: 50), @request
    )

    assert_equal 100, score.breakdown[:title]
    assert_not score.breakdown[:auto_select_allowed]
  end

  test "rejects an explicit volume conflict when metadata uses fullwidth digits" do
    title = "Гарри Поттер и Дары Смерти"
    @book.update!(title: "#{title} Том ２", author: "Джоан Роулинг")
    @request.update!(language: "ru")
    SettingsService.set(:audiobook_preferred_formats, [ "m4b" ])
    SettingsService.set(:audiobook_prefer_single_file, true)

    score = ReleaseScorer.score(
      @request.search_results.new(title: "Джоан Роулинг - #{title} Том 3 [RUS] M4B", seeders: 50), @request
    )

    assert_equal [ "2" ], SequenceMarker.numbers(@book.title)
    assert_equal 0, score.breakdown[:title]
    assert_not score.high_confidence?
  end

  test "rejects sequel numbers glued to a long title or following a language tag" do
    title = "Невероятные приключения путешественника во времени"
    @book.update!(title: title, author: "Сергей Козлов")
    @request.update!(language: "ru")

    [ "#{title}２ [RUS]", "#{title} [RUS] ２" ].each do |release_title|
      score = ReleaseScorer.score(
        @request.search_results.new(title: "Сергей Козлов - #{release_title} M4B", seeders: 50), @request
      )

      assert_equal 0, score.breakdown[:title], release_title
      assert_not score.breakdown[:auto_select_allowed], release_title
    end
  end

  test "keeps numbered release metadata from being scored as a sequel" do
    @book.update!(title: "Dune", author: "Frank Herbert")
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])

    {
      audiobook: [
        "Frank Herbert - Dune MP3 320",
        "Dune - Frank Herbert - MP3 320",
        "Frank Herbert - Dune [MP3 320]",
        "Frank Herbert - Dune MP3 2 CDs",
        "Frank Herbert - Dune M4B 64",
        "Frank Herbert - Dune English 64 M4B",
        "Frank Herbert - Dune English 320 MP3",
        "Frank Herbert - Dune English 12 hours M4B"
      ],
      ebook: [
        "Frank Herbert - Dune EPUB 2 files",
        "Frank Herbert - Dune [EPUB] 1 file",
        "Frank Herbert - Dune English 2 files EPUB",
        "Frank Herbert - Dune Retail 1 EPUB"
      ]
    }.each do |book_type, release_titles|
      @book.update!(book_type: book_type)
      release_titles.each do |release_title|
        score = ReleaseScorer.score(@request.search_results.new(title: release_title, seeders: 50), @request)

        assert_equal 100, score.breakdown[:title], release_title
        assert score.breakdown[:auto_select_allowed], release_title
      end
    end
  end

  test "scores an author-first cjk release of a short title" do
    @book.update!(title: "三体", author: "刘慈欣", book_type: :audiobook)
    @request.update!(language: "zh")

    score = ReleaseScorer.score(
      @request.search_results.new(title: "刘慈欣 - 三体 [CHS] M4B", seeders: 50),
      @request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert_equal 100, score.breakdown[:author], score.breakdown.inspect
    assert_includes score.detected_languages, "zh"
    assert_equal :audiobook, score.detected_format
    assert score.high_confidence?, score.total
    assert score.breakdown[:auto_select_allowed]
  end

  test "does not accept a cjk sequel distinguished only by a unicode numeral" do
    @book.update!(title: "三体", author: "刘慈欣", book_type: :audiobook)
    @request.update!(language: "zh")
    threshold = SettingsService.get(:auto_select_confidence_threshold, default: 90)

    score = ReleaseScorer.score(
      @request.search_results.new(title: "刘慈欣 - 三体Ⅱ：黑暗森林 [CHS] M4B", seeders: 50),
      @request
    )

    assert_operator score.breakdown[:title], :<, 100, score.breakdown.inspect
    assert_operator score.total, :<, threshold, score.breakdown.inspect
    assert_not score.high_confidence?, score.total.to_s
  end

  test "does not accept a cjk sequel distinguished by a spaced unicode numeral" do
    @book.update!(title: "三体", author: "刘慈欣", book_type: :audiobook)
    @request.update!(language: "zh")
    threshold = SettingsService.get(:auto_select_confidence_threshold, default: 90)

    [
      "刘慈欣 - 三体 Ⅱ：黑暗森林 [CHS] M4B",
      "刘慈欣 - 三体 2：黑暗森林 [CHS] M4B",
      "刘慈欣 - 三体 II：黑暗森林 [CHS] M4B",
      "刘慈欣 - 三体 第2部：黑暗森林 [CHS] M4B",
      "刘慈欣 - 三体 第2卷：黑暗森林 [CHS] M4B"
    ].each do |release_title|
      score = ReleaseScorer.score(
        @request.search_results.new(title: release_title, seeders: 50),
        @request
      )

      assert_operator score.breakdown[:title], :<, 100, "#{release_title} #{score.breakdown.inspect}"
      assert_operator score.total, :<, threshold, "#{release_title} total #{score.total} #{score.breakdown.inspect}"
      assert_not score.high_confidence?, "#{release_title} #{score.total}"
    end
  end

  test "does not auto-select a numbered sequel after the exact phrase is rejected" do
    SettingsService.set(:audiobook_preferred_formats, [ "m4b" ])
    SettingsService.set(:auto_select_confidence_threshold, 90)
    threshold = SettingsService.get(:auto_select_confidence_threshold)

    @book.update!(title: "Гарри Поттер и Дары Смерти", author: "Джоан Роулинг", book_type: :audiobook)
    @request.update!(language: "ru")
    potter = ReleaseScorer.score(
      SearchResult.new(
        title: "Джоан Роулинг - Гарри Поттер и Дары Смерти 2 RU M4B",
        seeders: 50
      ),
      @request
    )

    assert_operator potter.total, :<, threshold, potter.breakdown.inspect
    assert_not potter.high_confidence?, potter.total.to_s
    assert_not potter.breakdown[:auto_select_allowed], potter.breakdown.inspect

    @book.update!(title: "三体", author: "刘慈欣", book_type: :audiobook)
    @request.update!(language: "zh")
    forest = ReleaseScorer.score(
      SearchResult.new(
        title: "三体 Ⅱ:The Dark Forest - 刘慈欣 [CHS] M4B",
        seeders: 50
      ),
      @request
    )

    assert_operator forest.breakdown[:title], :<, 100, forest.breakdown.inspect
    assert_operator forest.total, :<, threshold, forest.breakdown.inspect
    assert_not forest.high_confidence?, forest.total.to_s
    assert_not forest.breakdown[:auto_select_allowed], forest.breakdown.inspect
  end

  test "does not auto-select a sequel numeral written with a unicode decimal digit" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:auto_select_confidence_threshold, 90)
    threshold = SettingsService.get(:auto_select_confidence_threshold)
    @book.update!(title: "أرض زيكولا", author: "عمرو عبد الحميد", book_type: :ebook)
    @request.update!(language: "ar")

    [
      "أرض زيكولا \u0662 - عمرو عبد الحميد Arabic EPUB",
      "أرض زيكولا \uFF12 - عمرو عبد الحميد Arabic EPUB"
    ].each do |release_title|
      score = ReleaseScorer.score(
        SearchResult.new(title: release_title, seeders: 50),
        @request
      )

      assert_operator score.total, :<, threshold, "#{release_title} #{score.breakdown.inspect}"
      assert_not score.high_confidence?, "#{release_title} #{score.total}"
      assert_not score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "keeps an exact title match when bitrate or a bracketed year follows it" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:auto_select_confidence_threshold, 90)
    threshold = SettingsService.get(:auto_select_confidence_threshold)

    @book.update!(title: "Dune", author: "Frank Herbert", book_type: :audiobook)
    @request.update!(language: "en")
    bitrate = ReleaseScorer.score(
      SearchResult.new(
        title: "Dune 128 kbps - Frank Herbert - English M4B",
        seeders: 50
      ),
      @request
    )

    assert_equal 100, bitrate.breakdown[:title], bitrate.breakdown.inspect
    assert_operator bitrate.total, :>=, threshold, bitrate.breakdown.inspect
    assert bitrate.high_confidence?, bitrate.total.to_s
    assert bitrate.breakdown[:auto_select_allowed], bitrate.breakdown.inspect

    sequel = ReleaseScorer.score(
      SearchResult.new(
        title: "Dune 2 - Frank Herbert - English M4B",
        seeders: 50
      ),
      @request
    )

    assert_operator sequel.total, :<, threshold, sequel.breakdown.inspect
    assert_not sequel.breakdown[:auto_select_allowed], sequel.breakdown.inspect

    @book.update!(title: "Hamlet", author: "William Shakespeare", book_type: :ebook)
    [
      "Hamlet (1603) - William Shakespeare English EPUB",
      "Hamlet [1603] - William Shakespeare English EPUB"
    ].each do |release_title|
      score = ReleaseScorer.score(
        SearchResult.new(title: release_title, seeders: 50),
        @request
      )

      assert_equal 100, score.breakdown[:title], "#{release_title} #{score.breakdown.inspect}"
      assert_operator score.total, :>=, threshold, "#{release_title} total #{score.total} #{score.breakdown.inspect}"
      assert score.high_confidence?, "#{release_title} #{score.total}"
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    @book.update!(title: "Hamlet (1603)")
    titled_year = ReleaseScorer.score(
      SearchResult.new(title: "Hamlet (1603) - William Shakespeare English EPUB", seeders: 50),
      @request
    )

    assert_equal 100, titled_year.breakdown[:title], titled_year.breakdown.inspect
    assert titled_year.breakdown[:auto_select_allowed], titled_year.breakdown.inspect
  end

  test "scores greek titles that differ only by final sigma as the same title" do
    @book.update!(author: "Όμηρος", book_type: :ebook)

    [ [ "ΦΩΣ", "Φως" ], [ "Φως", "ΦΩΣ" ] ].each do |book_title, release_title|
      @book.update!(title: book_title)
      score = ReleaseScorer.score(
        @request.search_results.new(title: "#{release_title} - Όμηρος", seeders: 50),
        @request
      )

      assert_equal 100, score.breakdown[:title], "#{book_title} vs #{release_title} #{score.breakdown.inspect}"
    end
  end

  test "scores a modifier-letter apostrophe against omitted and ascii forms" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])

    [ "\u02BC", "\u02BB" ].each do |mark|
      author = "Flannery O#{mark}Connor"
      assert_equal "flannery oconnor", TitleKey.new(author).canonical, mark.inspect
      assert_equal "enders game", TitleKey.new("Ender#{mark}s Game").canonical, mark.inspect
      @book.update!(title: "Wise Blood", author: author, book_type: :ebook)

      [
        "Wise Blood - Flannery OConnor English EPUB",
        "Wise Blood - Flannery O'Connor English EPUB",
        "Ender#{mark}s Game - Flannery OConnor English EPUB",
        "Ender's Game - Flannery O'Connor English EPUB"
      ].each do |release_title|
        @book.update!(title: release_title.start_with?("Wise") ? "Wise Blood" : "Ender#{mark}s Game")
        score = ReleaseScorer.score(
          @request.search_results.new(title: release_title, seeders: 50),
          @request
        )

        assert_equal 100, score.breakdown[:title], "#{author.inspect} #{release_title} #{score.breakdown.inspect}"
        assert_equal 100, score.breakdown[:author], "#{author.inspect} #{release_title} #{score.breakdown.inspect}"
        assert_operator score.total, :>=, 90, "#{release_title} total #{score.total}"
        assert score.high_confidence?, "#{release_title} #{score.total}"
        assert score.breakdown[:auto_select_allowed], release_title
      end
    end
  end

  test "preserves exact title and author matches with curly apostrophes" do
    [ "'", "’", "‘" ].each do |apostrophe|
      @book.update!(title: "Ender#{apostrophe}s Game", author: "O#{apostrophe}Connor")
      release = @request.search_results.new(
        title: "Enders Game OConnor English Audiobook M4B",
        seeders: 50
      )

      score = ReleaseScorer.score(release, @request)

      assert_equal 100, score.breakdown[:title]
      assert_equal 100, score.breakdown[:author]
      assert score.high_confidence?
      assert score.breakdown[:auto_select_allowed]
    end
  end

  test "scores elided apostrophe titles as exact matches against dotted scene releases" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:auto_select_confidence_threshold, 90)
    @request.update!(language: "fr")
    threshold = SettingsService.get(:auto_select_confidence_threshold, default: 90)

    [ "'", "’", "‘" ].each do |apostrophe|
      [
        [ "C#{apostrophe}est Random Title", "Some Author", "C.est.Random.Title.Some.Author.2026.Fr.[ePub]" ],
        [ "D#{apostrophe}Artagnan", "Alexandre Dumas", "D.Artagnan.Alexandre.Dumas.2026.Fr.[ePub]" ],
        [ "L#{apostrophe}Étranger", "Albert Camus", "L.Etranger.Albert.Camus.2026.Fr.[ePub]" ],
        [ "J#{apostrophe}irai cracher sur vos tombes", "Boris Vian", "J.irai.cracher.sur.vos.tombes.Boris.Vian.2026.Fr.[ePub]" ],
        [ "N#{apostrophe}importe quoi", "Some Author", "N.importe.quoi.Some.Author.2026.Fr.[ePub]" ],
        [ "S#{apostrophe}il vous plait", "Some Author", "S.il.vous.plait.Some.Author.2026.Fr.[ePub]" ],
        [ "Qu#{apostrophe}est-ce que c#{apostrophe}est", "Some Author", "Qu.est.ce.que.c.est.Some.Author.2026.Fr.[ePub]" ]
      ].each do |title, author, release_title|
        @book.update!(title: title, author: author, book_type: :ebook)
        score = ReleaseScorer.score(
          @request.search_results.new(title: release_title, seeders: 50),
          @request
        )

        assert_equal 100, score.breakdown[:title], "#{title} => #{score.breakdown.inspect}"
        assert_operator score.total, :>=, threshold, "#{title} total #{score.total} is below auto-select confidence"
        assert score.high_confidence?, "#{title} total #{score.total}"
        assert score.breakdown[:auto_select_allowed], title
      end
    end
  end

  test "keeps exact matches for English contractions" do
    @book.update!(title: "Ender's Game", author: "Orson Scott Card")
    [
      "Ender's Game Orson Scott Card English Audiobook M4B",
      "Enders Game Orson Scott Card English Audiobook M4B",
      "Enders.Game.Orson.Scott.Card.English.Audiobook.M4B"
    ].each do |release_title|
      score = ReleaseScorer.score(
        @request.search_results.new(title: release_title, seeders: 50),
        @request
      )

      assert_equal 100, score.breakdown[:title], release_title
      assert_equal 100, score.breakdown[:author], release_title
      assert score.high_confidence?, "#{release_title} total #{score.total}"
      assert score.breakdown[:auto_select_allowed], release_title
    end
  end

  test "matches canonically decomposed accents in titles and authors" do
    @book.update!(
      title: "Die Bücherdiebin".unicode_normalize(:nfd),
      author: "Jürgen Weiß".unicode_normalize(:nfd)
    )

    [ "Die Bucherdiebin Jurgen Weiss", "Die Bücherdiebin Jürgen Weiß".unicode_normalize(:nfd) ].each do |name|
      release = @request.search_results.new(title: "#{name} English Audiobook M4B", seeders: 50)
      score = ReleaseScorer.score(release, @request)

      assert_equal 100, score.breakdown[:title]
      assert_equal 100, score.breakdown[:author]
      assert score.high_confidence?
    end
  end

  test "preserves punctuationless title and author matches" do
    [
      [ "Catch-22", "Joseph Heller", "Catch22 Joseph Heller" ],
      [ "Catch22", "Joseph Heller", "Catch-22 Joseph Heller" ],
      [ "R.U.R.", "Karel Capek", "RUR Karel Capek" ],
      [ "The Hobbit", "J.R.R. Tolkien", "The Hobbit JRR Tolkien" ]
    ].each do |title, author, release_title|
      @book.update!(title: title, author: author)
      release = @request.search_results.new(title: "#{release_title} English Audiobook M4B", seeders: 50)
      score = ReleaseScorer.score(release, @request)

      assert_equal 100, score.breakdown[:title], title
      assert_equal 100, score.breakdown[:author], author
      assert score.high_confidence?
      assert score.breakdown[:auto_select_allowed]
    end
  end

  test "does not crash or award an author match when transliteration has no matching letters" do
    @book.update!(title: "The Three Body Problem", author: "刘慈欣")
    release = @request.search_results.new(title: "The Three Body Problem English Audiobook M4B", seeders: 50)
    score = ReleaseScorer.score(release, @request)

    assert_equal 100, score.breakdown[:title]
    assert_equal 0, score.breakdown[:author]
    assert_not score.high_confidence?
  end

  test "does not treat R.U.R. as a short title" do
    key = TitleKey.new("R.U.R.")

    assert_equal "r u r", key.canonical
    assert_includes key.forms, "rur"
    assert_not key.short?
    assert TitleKey.new("RUR").short?

    @book.update!(title: "R.U.R.", author: "Karel Capek")
    [
      "RUR Karel Capek",
      "Collected RUR Karel Capek",
      "Collected R.U.R. Karel Capek"
    ].each do |release_title|
      score = ReleaseScorer.score(@request.search_results.new(title: release_title), @request)

      assert_equal 100, score.breakdown[:title], release_title
    end
  end

  test "punctuationless title matching preserves phrase and short alias boundaries" do
    [
      [ "Catch-22", "Catch220 Joseph Heller" ],
      [ "Catch-22", "Scatch22 Joseph Heller" ],
      [ "RUR", "Collected R.U.R. Karel Capek" ]
    ].each do |title, release_title|
      @book.update!(title: title)
      score = ReleaseScorer.score(@request.search_results.new(title: release_title), @request)

      assert_operator score.breakdown[:title], :<, 100, release_title
    end

    @book.update!(title: "Catch-22 / R.U.R.")
    partial = ReleaseScorer.score(@request.search_results.new(title: "Catch22 English Audiobook M4B"), @request)
    full = ReleaseScorer.score(@request.search_results.new(title: "Catch22 RUR English Audiobook M4B"), @request)

    assert_equal 100, partial.breakdown[:title]
    assert_not partial.breakdown[:auto_select_allowed]
    assert_equal 100, full.breakdown[:title]
    assert full.breakdown[:auto_select_allowed]
  end

  test "rewards an exact comic issue and rejects a conflicting issue" do
    book = Book.create!(
      title: "Saga",
      author: "Brian K. Vaughan",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-437",
      issue_number: "7",
      series: "Saga",
      series_position: "7"
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    exact = SearchResult.new(title: "Saga #7 English Comic CBZ", seeders: 50)
    conflicting = SearchResult.new(title: "Saga #8 English Comic CBZ", seeders: 50)

    exact_score = ReleaseScorer.score(exact, request)
    conflicting_score = ReleaseScorer.score(conflicting, request)

    assert_operator exact_score.total, :>, conflicting_score.total
    assert_operator exact_score.total, :>=, 90
    assert_equal :exact, exact_score.breakdown[:issue_match]
    assert_equal "7", exact_score.breakdown[:detected_issue_number]
    assert_equal :mismatch, conflicting_score.breakdown[:issue_match]
    assert_equal 0, conflicting_score.total
    assert_not conflicting_score.breakdown[:auto_select_allowed]
  end

  test "accepts standard release delimiters after an exact comic issue" do
    book = Book.create!(
      title: "Saga",
      author: "Brian K. Vaughan",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-437-delimiters",
      issue_number: "54",
      series: "Saga",
      series_position: "54"
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    [
      "Saga.#054.English.Comic.CBZ",
      "Saga_#054_English_Comic_CBZ"
    ].each do |title|
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), request)

      assert_equal :exact, score.breakdown[:issue_match], title
      assert_operator score.total, :>=, 80, title
      assert score.breakdown[:auto_select_allowed], title
    end
  end

  test "requires an explicit comic run year to match the series start year" do
    book = Book.create!(
      title: "Batman - #1 - The Legend of the Batman",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-438",
      issue_number: "1",
      series: "Batman",
      release_date: Date.new(2018, 4, 1),
      series_start_year: 1940
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    correct_titles = [
      "(1940) Batman #001 English Comic CBZ",
      "[1940] Batman #001 English Comic CBZ",
      "Batman (1940) #001 English Comic CBZ",
      "Batman [1940] #001 English Comic CBZ",
      "Batman #001 (1940) English Comic CBZ",
      "Batman #001 English Comic CBZ [1940]",
      "(1940) Batman #001 English Comic CBZ [1940]"
    ]
    conflicting_titles = [
      "(2016) Batman #001 English Comic CBZ",
      "[2016] Batman #001 English Comic CBZ",
      "Batman (2016) #001 English Comic CBZ",
      "Batman [2016] #001 English Comic CBZ",
      "Batman #001 (2016) English Comic CBZ",
      "Batman #001 English Comic CBZ [2016]",
      "Batman (1940) #001 English Comic CBZ [2016]",
      "Batman #001 English Comic CBZ [2018]"
    ]

    correct_titles.each do |title|
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), request)

      assert_equal :exact, score.breakdown[:issue_match], title
      assert score.breakdown[:auto_select_allowed], title
    end
    conflicting_titles.each do |title|
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), request)

      assert_equal :unknown, score.breakdown[:issue_match], title
      assert_operator score.total, :<, 50, title
      assert_not score.breakdown[:auto_select_allowed], title
    end
  end

  test "does not trust an explicit comic run year before volume metadata is backfilled" do
    book = Book.create!(
      title: "Batman - #1 - The Legend of the Batman",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-105811",
      issue_number: "1",
      series: "Batman",
      series_position: "1",
      series_start_year: nil
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    yearless_score = ReleaseScorer.score(
      SearchResult.new(title: "Batman #001 English Comic CBZ", seeders: 50),
      request
    )
    unverified_year_score = ReleaseScorer.score(
      SearchResult.new(title: "Batman #001 (2016) English Comic CBZ", seeders: 50),
      request
    )

    assert_equal :exact, yearless_score.breakdown[:issue_match]
    assert yearless_score.breakdown[:auto_select_allowed]
    assert_equal :unknown, unverified_year_score.breakdown[:issue_match]
    assert_operator unverified_year_score.total, :<, 50
    assert_not unverified_year_score.breakdown[:auto_select_allowed]
  end

  test "treats comic issue ranges and lists as ambiguous" do
    book = Book.create!(
      title: "Saga",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-439",
      issue_number: "1",
      series: "Saga"
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    [
      "Saga 1-12 English Comic CBZ",
      "Saga #001-#006 English Comic CBZ",
      "Saga #001,#002 English Comic CBZ",
      "Saga #001 #002 English Comic CBZ",
      "Saga #001/#002 English Comic CBZ",
      "Saga.#001.#002.English.Comic.CBZ",
      "Saga #001; #002 English Comic CBZ",
      "Saga #001 thru #006 English Comic CBZ",
      "Saga #001 through 006 English Comic CBZ",
      "Saga #001 (Digital) #002 English Comic CBZ"
    ].each do |title|
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), request)

      assert_equal :unknown, score.breakdown[:issue_match], title
      assert_operator score.total, :>, 0, title
      assert_operator score.total, :<, 50, title
      assert_not score.breakdown[:auto_select_allowed], title
    end
  end

  test "treats explicitly marked year-shaped values as additional issues" do
    book = Book.create!(
      title: "2000 AD - #2000",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "2000",
      series: "2000 AD"
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    [
      "2000.AD #2000 and #2012 English Comic CBZ",
      "2000 AD #2000 plus issue 2012 English Comic CBZ",
      "2000 AD #2000 with No. #2012 English Comic CBZ",
      "2000 AD #2000 and number 2012 English Comic CBZ"
    ].each do |title|
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), request)

      assert_equal :unknown, score.breakdown[:issue_match], title
      assert_not score.breakdown[:auto_select_allowed], title
    end

    unmarked_year = ReleaseScorer.score(
      SearchResult.new(title: "2000 AD #2000 published 2012 English Comic CBZ", seeders: 50),
      request
    )

    assert_equal :exact, unmarked_year.breakdown[:issue_match]
    assert unmarked_year.breakdown[:auto_select_allowed]
  end

  test "matches punctuated comic series without matching normalized lookalikes" do
    spider_man = Book.create!(
      title: "Spider-Man - #7",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "7",
      series: "Spider-Man"
    )
    spider_man_request = Request.create!(book: spider_man, user: @user, status: :pending, language: "en")

    exact = ReleaseScorer.score(SearchResult.new(title: "Spider-Man #7 English Comic CBZ", seeders: 50), spider_man_request)
    lookalike = ReleaseScorer.score(SearchResult.new(title: "Spiderwoman #7 English Comic CBZ", seeders: 50), spider_man_request)

    assert_equal :exact, exact.breakdown[:issue_match]
    assert_equal :unknown, lookalike.breakdown[:issue_match]

    x_series = Book.create!(
      title: "X - #7",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "7",
      series: "X"
    )
    x_request = Request.create!(book: x_series, user: @user, status: :pending, language: "en")

    assert_equal :exact,
      ReleaseScorer.score(SearchResult.new(title: "X #7 English Comic CBZ", seeders: 50), x_request).breakdown[:issue_match]
    assert_equal :unknown,
      ReleaseScorer.score(SearchResult.new(title: "10 #7 English Comic CBZ", seeders: 50), x_request).breakdown[:issue_match]

    numeric_series = Book.create!(
      title: "52 - #7",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "7",
      series: "52"
    )
    numeric_request = Request.create!(book: numeric_series, user: @user, status: :pending, language: "en")

    assert_equal :exact,
      ReleaseScorer.score(SearchResult.new(title: "52 #007 English Comic CBZ", seeders: 50), numeric_request).breakdown[:issue_match]
    assert_equal :exact,
      ReleaseScorer.score(SearchResult.new(title: "(1940) 52 #007 English Comic CBZ", seeders: 50), numeric_request).breakdown[:issue_match]
    assert_equal :unknown,
      ReleaseScorer.score(SearchResult.new(title: "Area 52 #007 English Comic CBZ", seeders: 50), numeric_request).breakdown[:issue_match]
    assert_equal :unknown,
      ReleaseScorer.score(SearchResult.new(title: "Batman #52 - #007 English Comic CBZ", seeders: 50), numeric_request).breakdown[:issue_match]
  end

  test "does not consume issue markers as numeric series punctuation" do
    [
      [ "X-23", "7", "X-23 #007 English Comic CBZ", "X #23 #007 English Comic CBZ" ],
      [ "Batman '66", "1", "Batman '66 #001 English Comic CBZ", "Batman #66 #001 English Comic CBZ" ]
    ].each do |series, issue, exact_title, conflicting_title|
      book = Book.create!(
        title: "#{series} - ##{issue}",
        book_type: :comicbook,
        content_kind: :graphic,
        issue_number: issue,
        series: series
      )
      request = Request.create!(book: book, user: @user, status: :pending, language: "en")

      exact = ReleaseScorer.score(SearchResult.new(title: exact_title, seeders: 50), request)
      conflicting = ReleaseScorer.score(SearchResult.new(title: conflicting_title, seeders: 50), request)

      assert_equal :exact, exact.breakdown[:issue_match], exact_title
      assert exact.breakdown[:auto_select_allowed], exact_title
      assert_equal :unknown, conflicting.breakdown[:issue_match], conflicting_title
      assert_not conflicting.breakdown[:auto_select_allowed], conflicting_title
    end
  end

  test "requires the comic series to occupy the leading release identity segment" do
    book = Book.create!(
      title: "X - #7",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "7",
      series: "X"
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    score = ReleaseScorer.score(
      SearchResult.new(title: "Generation X #007 English Comic CBZ", seeders: 50),
      request
    )

    assert_equal :unknown, score.breakdown[:issue_match]
    assert_operator score.total, :<, 50
    assert_not score.breakdown[:auto_select_allowed]
  end

  test "treats whitespace-separated issues as ambiguous but not a standalone year" do
    book = Book.create!(
      title: "Saga - #1",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "1",
      series: "Saga",
      release_date: Date.new(2012, 3, 14)
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    pack_score = ReleaseScorer.score(
      SearchResult.new(title: "Saga #001 002 English Comic CBZ", seeders: 50),
      request
    )
    year_score = ReleaseScorer.score(
      SearchResult.new(title: "Saga #001 2012 English Comic CBZ", seeders: 50),
      request
    )

    assert_equal :unknown, pack_score.breakdown[:issue_match]
    assert_not pack_score.breakdown[:auto_select_allowed]
    assert_equal :exact, year_score.breakdown[:issue_match]
    assert year_score.breakdown[:auto_select_allowed]
  end

  test "validates standalone release years outside the matched series and issue spans" do
    batman = Book.create!(
      title: "Batman - #1",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "1",
      series: "Batman",
      release_date: Date.new(2018, 4, 1),
      series_start_year: 1940
    )
    batman_request = Request.create!(book: batman, user: @user, status: :pending, language: "en")

    conflicting_titles = [
      "2016 Batman #001 English Comic CBZ",
      "Batman #001 English Comic CBZ 2016"
    ]
    matching_titles = [
      "1940 Batman #001 English Comic CBZ",
      "Batman #001 English Comic CBZ 1940"
    ]

    conflicting_titles.each do |title|
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), batman_request)

      assert_equal :unknown, score.breakdown[:issue_match], title
      assert_not score.breakdown[:auto_select_allowed], title
    end
    matching_titles.each do |title|
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), batman_request)

      assert_equal :exact, score.breakdown[:issue_match], title
      assert score.breakdown[:auto_select_allowed], title
    end

    numbered_series = Book.create!(
      title: "2000 AD - #7",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "7",
      series: "2000 AD",
      release_date: Date.new(1977, 3, 5)
    )
    numbered_request = Request.create!(book: numbered_series, user: @user, status: :pending, language: "en")
    numbered_score = ReleaseScorer.score(
      SearchResult.new(title: "2000.AD #007 English Comic CBZ", seeders: 50),
      numbered_request
    )
    assert_equal :exact, numbered_score.breakdown[:issue_match]

    high_issue = Book.create!(
      title: "Saga - #2000",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "2000",
      series: "Saga",
      release_date: Date.new(2024, 1, 1)
    )
    high_issue_request = Request.create!(book: high_issue, user: @user, status: :pending, language: "en")
    high_issue_score = ReleaseScorer.score(
      SearchResult.new(title: "Saga #2000 English Comic CBZ", seeders: 50),
      high_issue_request
    )
    assert_equal :exact, high_issue_score.breakdown[:issue_match]
  end

  test "normalizes padded numeric stems in comic issue labels" do
    [ [ "7A", "Saga 007A English Comic CBZ" ], [ "7.5", "Saga 007.5 English Comic CBZ" ] ].each do |issue, title|
      book = Book.create!(
        title: "Saga - ##{issue}",
        book_type: :comicbook,
        content_kind: :graphic,
        issue_number: issue,
        series: "Saga"
      )
      request = Request.create!(book: book, user: @user, status: :pending, language: "en")
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), request)

      assert_equal :exact, score.breakdown[:issue_match], title
      assert score.breakdown[:auto_select_allowed], title
    end
  end

  test "requires a complete canonical comic issue label" do
    plain_issue = Book.create!(
      title: "Saga - #1",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "1",
      series: "Saga"
    )
    plain_request = Request.create!(book: plain_issue, user: @user, status: :pending, language: "en")
    suffixed_title = "Saga #1-A English Comic CBZ"

    ambiguous = ReleaseScorer.score(SearchResult.new(title: suffixed_title, seeders: 50), plain_request)

    assert_equal :unknown, ambiguous.breakdown[:issue_match]
    assert_not ambiguous.breakdown[:auto_select_allowed]
    assert_operator ambiguous.total, :<, 50

    suffixed_issue = Book.create!(
      title: "Saga - #1-A",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "1-A",
      series: "Saga"
    )
    suffixed_request = Request.create!(book: suffixed_issue, user: @user, status: :pending, language: "en")
    exact = ReleaseScorer.score(SearchResult.new(title: suffixed_title, seeders: 50), suffixed_request)

    assert_equal :exact, exact.breakdown[:issue_match]
    assert exact.breakdown[:auto_select_allowed]
  end

  test "does not interpret punctuation-extended series identities as unmarked issues" do
    [
      [ "X", "23", "X-23 English Comic CBZ" ],
      [ "Batman", "66", "Batman-66 English Comic CBZ" ],
      [ "52", "1", "52.1 English Comic CBZ" ]
    ].each do |series, issue, title|
      book = Book.create!(
        title: "#{series} - ##{issue}",
        book_type: :comicbook,
        content_kind: :graphic,
        issue_number: issue,
        series: series
      )
      request = Request.create!(book: book, user: @user, status: :pending, language: "en")
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), request)

      assert_equal :unknown, score.breakdown[:issue_match], title
      assert_not score.breakdown[:auto_select_allowed], title
    end

    batman = Book.create!(
      title: "Batman - #1",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "1",
      series: "Batman"
    )
    request = Request.create!(book: batman, user: @user, status: :pending, language: "en")
    plain = ReleaseScorer.score(SearchResult.new(title: "Batman 001 English Comic CBZ", seeders: 50), request)

    assert_equal :exact, plain.breakdown[:issue_match]
    assert plain.breakdown[:auto_select_allowed]
  end

  test "treats any later standalone issue-shaped number as ambiguous" do
    book = Book.create!(
      title: "Saga - #1",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "1",
      series: "Saga",
      release_date: Date.new(2012, 3, 14)
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    [
      "Saga #1 y 2 English Comic CBZ",
      "Saga #1 et 2 English Comic CBZ",
      "Saga #1 und 2 English Comic CBZ",
      "Saga #1 plus 2 English Comic CBZ"
    ].each do |title|
      score = ReleaseScorer.score(SearchResult.new(title: title, seeders: 50), request)

      assert_equal :unknown, score.breakdown[:issue_match], title
      assert_not score.breakdown[:auto_select_allowed], title
    end

    matching_year = ReleaseScorer.score(
      SearchResult.new(title: "Saga #1 published 2012 English Comic CBZ", seeders: 50),
      request
    )

    assert_equal :exact, matching_year.breakdown[:issue_match]
    assert matching_year.breakdown[:auto_select_allowed]
  end

  test "does not reject conflicting alphanumeric comic issue labels" do
    book = Book.create!(
      title: "Saga",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-440",
      issue_number: "7A",
      series: "Saga"
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    exact = SearchResult.new(title: "Saga #7A English Comic CBZ", seeders: 50)
    conflicting = SearchResult.new(title: "Saga #7B English Comic CBZ", seeders: 50)

    exact_score = ReleaseScorer.score(exact, request)
    conflicting_score = ReleaseScorer.score(conflicting, request)

    assert_equal :exact, exact_score.breakdown[:issue_match]
    assert_equal :unknown, conflicting_score.breakdown[:issue_match]
    assert_operator conflicting_score.total, :>, 0
    assert_operator conflicting_score.total, :<, 50
    assert_not conflicting_score.breakdown[:auto_select_allowed]
  end

  test "does not treat a Comic Vine volume position as an issue number" do
    book = Book.create!(
      title: "Saga Deluxe Volume",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4050-442",
      issue_number: nil,
      series: "Saga",
      series_position: "7"
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    release = SearchResult.new(title: "Saga Deluxe Volume English Comic CBZ", seeders: 50)

    score = ReleaseScorer.score(release, request)

    assert_not score.breakdown.key?(:issue_match)
    assert score.breakdown[:auto_select_allowed]
  end

  test "scores health based on seeders" do
    search_result = @request.search_results.create!(
      guid: "test-9",
      title: "The Name of the Wind",
      seeders: 0
    )

    result = ReleaseScorer.score(search_result, @request)

    assert result.breakdown[:health] == 0
  end

  test "scores health high for many seeders" do
    search_result = @request.search_results.create!(
      guid: "test-10",
      title: "The Name of the Wind",
      seeders: 100
    )

    result = ReleaseScorer.score(search_result, @request)

    assert result.breakdown[:health] >= 90
  end

  test "high_confidence returns true for score >= 90" do
    result = ReleaseScorer::Result.new(
      total: 92,
      breakdown: {},
      detected_languages: [],
      detected_format: nil
    )

    assert result.high_confidence?
    refute result.medium_confidence?
    refute result.low_confidence?
  end

  test "medium_confidence returns true for score 70-89" do
    result = ReleaseScorer::Result.new(
      total: 75,
      breakdown: {},
      detected_languages: [],
      detected_format: nil
    )

    refute result.high_confidence?
    assert result.medium_confidence?
    refute result.low_confidence?
  end

  test "low_confidence returns true for score < 70" do
    result = ReleaseScorer::Result.new(
      total: 45,
      breakdown: {},
      detected_languages: [],
      detected_format: nil
    )

    refute result.high_confidence?
    refute result.medium_confidence?
    assert result.low_confidence?
  end

  test "scores a cross-language volume marker as an exact title match" do
    score_for = lambda do |title, release_title|
      book = Book.create!(title: title, author: "Andrzej Sapkowski", book_type: :ebook)
      request = Request.create!(book: book, user: @user, status: :pending, language: "en")
      ReleaseScorer.score(SearchResult.new(title: release_title, seeders: 50), request)
    end
    baseline = score_for.call(
      "The Witcher Part 2",
      "The Witcher Part 2 - Andrzej Sapkowski EPUB"
    )

    assert_equal 100, baseline.breakdown[:title]
    [
      "The Witcher Tome 2 - Andrzej Sapkowski EPUB",
      "The Witcher Partie 2 - Andrzej Sapkowski EPUB",
      "The Witcher Livre 2 - Andrzej Sapkowski EPUB",
      "The Witcher T2 - Andrzej Sapkowski EPUB",
      "The Witcher T.2 - Andrzej Sapkowski EPUB",
      "The Witcher T02 - Andrzej Sapkowski EPUB",
      "The Witcher Band 2 - Andrzej Sapkowski EPUB",
      "The Witcher Teil 2 - Andrzej Sapkowski EPUB",
      "The Witcher Buch 2 - Andrzej Sapkowski EPUB",
      "The Witcher Tomo 2 - Andrzej Sapkowski EPUB",
      "The Witcher Parte 2 - Andrzej Sapkowski EPUB",
      "The Witcher Libro 2 - Andrzej Sapkowski EPUB",
      "The Witcher Livro 2 - Andrzej Sapkowski EPUB",
      "The Witcher Volumen 2 - Andrzej Sapkowski EPUB",
      "The Witcher Deel 2 - Andrzej Sapkowski EPUB",
      "The Witcher Boek 2 - Andrzej Sapkowski EPUB",
      "The Witcher Tome II - Andrzej Sapkowski EPUB",
      "The Witcher Part. 2 - Andrzej Sapkowski EPUB",
      "The Witcher Volume 2 - Andrzej Sapkowski EPUB",
      "The Witcher Book 2 - Andrzej Sapkowski EPUB"
    ].each do |release_title|
      score = score_for.call("The Witcher Part 2", release_title)

      assert_equal baseline.breakdown[:title], score.breakdown[:title], release_title
      assert_equal baseline.total, score.total, release_title
    end
  end

  test "scores agreeing split-volume numbers as an exact title match" do
    book = Book.create!(
      title: "Chronicles of the Northern Sea Tome 3 Partie 1",
      author: "Ada Lovelace",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "Chronicles of the Northern Sea Book 3 Part 1 - Ada Lovelace EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title]
  end

  test "does not score a different volume number as the same title" do
    book = Book.create!(
      title: "Chronicles of the Northern Sea Book 2",
      author: "Ada Lovelace",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "Chronicles of the Northern Sea Tome 3 - Ada Lovelace EPUB", seeders: 50),
      request
    )

    assert_equal 0, score.breakdown[:title]
  end

  test "does not score pocket splits that differ by part as the same title" do
    book = Book.create!(
      title: "Chronicles of the Northern Sea Tome 3 Partie 1",
      author: "Ada Lovelace",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "Chronicles of the Northern Sea Tome 3 Partie 2 - Ada Lovelace EPUB", seeders: 50),
      request
    )

    assert_equal 0, score.breakdown[:title]
  end

  test "scores abbreviated author initials above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "The Red Book", author: "Carl Gustav Jung", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "The Red Book C. G. Jung English EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
    assert score.high_confidence?, score.total.to_s
  end

  test "scores a parenthesized publication year above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "The Jungle Book", author: "Rudyard Kipling", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "Rudyard Kipling - The Jungle Book (1894) English EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
    assert score.high_confidence?, score.total.to_s
  end

  test "scores a possessive author title above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(
      title: "William Shakespeare's Hamlet",
      author: "William Shakespeare",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(
        title: "William Shakespeare's Hamlet - William Shakespeare English EPUB",
        seeders: 50
      ),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
    assert score.high_confidence?, score.total.to_s
  end

  test "does not score author initials as a volume marker" do
    book = Book.create!(title: "The Red Book", author: "C. G. Jung", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "The Red Book C. G. Jung English EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title]
  end

  test "still scores a real volume when the release also names the author" do
    book = Book.create!(title: "The Red Book Volume 2", author: "C. G. Jung", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    matching = ReleaseScorer.score(
      SearchResult.new(title: "The Red Book Volume 2 C. G. Jung English EPUB", seeders: 50),
      request
    )
    conflicting = ReleaseScorer.score(
      SearchResult.new(title: "The Red Book Volume 3 C. G. Jung English EPUB", seeders: 50),
      request
    )

    assert_equal 100, matching.breakdown[:title]
    assert_equal 0, conflicting.breakdown[:title]
  end

  test "scores a contraction the same as the title without inventing a volume" do
    book = Book.create!(title: "Don't I Know You?", author: "Ada Lovelace", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "Dont I Know You Ada Lovelace EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title]
  end

  test "scores a hyphenated part release as the spaced part" do
    book = Book.create!(title: "Dune Part 2", author: "Frank Herbert", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "Dune Part-2 - Frank Herbert EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title]
  end

  test "scores a hashed volume marker as the spelled volume" do
    book = Book.create!(title: "Bleach Volume 2", author: "Tite Kubo", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "Bleach Vol. #2 Tite Kubo EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title]
  end

  test "does not treat an unnumbered marker word as a volume while scoring" do
    brothers = Book.create!(title: "Band of Brothers", author: "Stephen E. Ambrose", book_type: :ebook)
    parte = Book.create!(title: "La parte oscura del libro", author: "Mariana Enriquez", book_type: :ebook)
    brothers_request = Request.create!(book: brothers, user: @user, status: :pending, language: "en")
    parte_request = Request.create!(book: parte, user: @user, status: :pending, language: "es")

    assert_equal 100, ReleaseScorer.score(
      SearchResult.new(title: "Band of Brothers - Stephen E. Ambrose EPUB", seeders: 50),
      brothers_request
    ).breakdown[:title]
    assert_operator ReleaseScorer.score(
      SearchResult.new(title: "Tome 2 - Stephen E. Ambrose EPUB", seeders: 50),
      brothers_request
    ).breakdown[:title], :<, 100
    assert_equal 100, ReleaseScorer.score(
      SearchResult.new(title: "La parte oscura del libro - Mariana Enriquez EPUB", seeders: 50),
      parte_request
    ).breakdown[:title]
    assert_operator ReleaseScorer.score(
      SearchResult.new(title: "Libro 2 - Mariana Enriquez EPUB", seeders: 50),
      parte_request
    ).breakdown[:title], :<, 100
  end

  test "scores an underscored volume marker above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "Attack on Titan Vol 2", author: "Hajime Isayama", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "Attack_on_Titan_Vol_2 - Hajime Isayama English EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
    assert score.high_confidence?, score.total.to_s
  end

  test "scores a dotted possessive title above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(
      title: "William Shakespeare's Hamlet",
      author: "William Shakespeare",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(
        title: "William.Shakespeare.s.Hamlet.-.William.Shakespeare.English.EPUB",
        seeders: 50
      ),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
    assert score.high_confidence?, score.total.to_s
  end

  test "scores an extra undotted middle initial above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "The Red Book", author: "Carl Jung", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "The Red Book C G Jung English EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert score.breakdown[:auto_select_allowed], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
    assert score.high_confidence?, score.total.to_s
  end

  test "scores undotted author initials above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "The Red Book", author: "Carl Gustav Jung", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    [
      "The Red Book C G Jung English EPUB",
      "The Red Book C. Jung English EPUB"
    ].each do |release_title|
      score = ReleaseScorer.score(
        SearchResult.new(title: release_title, seeders: 50),
        request
      )

      assert_equal 100, score.breakdown[:title], "#{release_title} #{score.breakdown.inspect}"
      assert_operator score.total, :>=, 90, "#{release_title} total #{score.total} breakdown #{score.breakdown.inspect}"
      assert score.high_confidence?, "#{release_title} #{score.total}"
    end
  end

  test "scores the author inside the title when only the volume marker differs" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(
      title: "The Collected Works of C. G. Jung Volume 1",
      author: "C. G. Jung",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(
        title: "The Collected Works of C. G. Jung Band 1 - C. G. Jung English EPUB",
        seeders: 50
      ),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
  end

  test "scores a curly apostrophe volume against a straight apostrophe release" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(
      title: "L\u2019Attaque des Titans Volume 2",
      author: "Hajime Isayama",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(title: "L'Attaque des Titans Volume 2 - Hajime Isayama EPUB", seeders: 50),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
  end

  test "scores an abbreviated roman volume before a part label above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(
      title: "Les Mis\u00E9rables Tome 5 Partie 1",
      author: "Victor Hugo",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "fr")
    score = ReleaseScorer.score(
      SearchResult.new(
        title: "Les Miserables T. V Partie 1 - Victor Hugo French EPUB",
        seeders: 50
      ),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert score.breakdown[:auto_select_allowed], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
    assert score.high_confidence?, score.total.to_s
  end

  test "scores a terminal roman volume when the author is also inside the title" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(
      title: "The Collected Works of Carl Gustav Jung Volume I",
      author: "Carl Gustav Jung",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score = ReleaseScorer.score(
      SearchResult.new(
        title: "The Collected Works of Carl Gustav Jung Volume I - Carl Gustav Jung English EPUB",
        seeders: 50
      ),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert score.breakdown[:auto_select_allowed], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
    assert score.high_confidence?, score.total.to_s
  end

  test "scores a roman volume followed by a novel subtitle above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "The Dark Tower Book V", author: "Stephen King", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    [
      "The Dark Tower Book V A Novel - Stephen King English EPUB",
      "The.Dark.Tower.Book.V.A.Novel.-.Stephen.King.English.EPUB"
    ].each do |release_title|
      score = ReleaseScorer.score(
        SearchResult.new(title: release_title, seeders: 50),
        request
      )

      assert_equal 100, score.breakdown[:title], "#{release_title} #{score.breakdown.inspect}"
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
      assert_operator score.total, :>=, 90, "#{release_title} total #{score.total} breakdown #{score.breakdown.inspect}"
      assert score.high_confidence?, "#{release_title} #{score.total}"
    end
  end

  test "scores an abbreviated roman volume before a language code above the auto-select threshold" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(
      title: "Les Mis\u00E9rables T. V",
      author: "Victor Hugo",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: @user, status: :pending, language: "fr")
    score = ReleaseScorer.score(
      SearchResult.new(
        title: "Victor.Hugo.-.Les.Miserables.T.V.FR.EPUB",
        seeders: 50
      ),
      request
    )

    assert_equal 100, score.breakdown[:title], score.breakdown.inspect
    assert score.breakdown[:auto_select_allowed], score.breakdown.inspect
    assert_operator score.total, :>=, 90, "total #{score.total} breakdown #{score.breakdown.inspect}"
    assert score.high_confidence?, score.total.to_s
  end

  test "optional file size limits score down only releases outside the range" do
    assert_equal({ title: 40, author: 20, language: 25, format: 10, health: 5 }, ReleaseScorer::WEIGHTS)

    baseline = wind_score(size_bytes: 10.megabytes)
    SettingsService.set(:audiobook_min_file_size, "")
    SettingsService.set(:audiobook_max_file_size, "")
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "")

    blank = wind_score(size_bytes: 100)
    assert_equal baseline.total, blank.total
    assert_equal 0, blank.breakdown[:file_size_adjustment].to_i
    assert_nil blank.breakdown[:file_size_status]
    assert blank.breakdown[:auto_select_allowed]

    SettingsService.set(:audiobook_min_file_size, "50 MB")
    SettingsService.set(:audiobook_max_file_size, "2 GB")

    inside = wind_score(size_bytes: 50.megabytes)
    at_max = wind_score(size_bytes: 2.gigabytes)
    [ inside, at_max ].each do |score|
      assert_equal baseline.total, score.total
      assert_equal 0, score.breakdown[:file_size_adjustment]
      assert_equal "within", score.breakdown[:file_size_status]
      assert score.breakdown[:auto_select_allowed]
      assert_equal baseline.breakdown[:preference_adjustment], score.breakdown[:preference_adjustment]
    end

    below = wind_score(size_bytes: 50.megabytes - 1)
    above = wind_score(size_bytes: 2.gigabytes + 1)
    [ below, above ].each do |score|
      %i[title author language format health].each do |component|
        assert_equal baseline.breakdown[component], score.breakdown[component], component
      end
      assert_equal baseline.breakdown[:preference_adjustment], score.breakdown[:preference_adjustment]
      assert_equal ReleaseScorer::FILE_SIZE_OUT_OF_RANGE_PENALTY, score.breakdown[:file_size_adjustment]
      assert_equal baseline.total + ReleaseScorer::FILE_SIZE_OUT_OF_RANGE_PENALTY, score.total
      refute score.breakdown[:auto_select_allowed]
    end
    assert_equal "below_min", below.breakdown[:file_size_status]
    assert_equal "above_max", above.breakdown[:file_size_status]

    unknown = wind_score(size_bytes: nil)
    assert_equal baseline.total, unknown.total
    assert_equal 0, unknown.breakdown[:file_size_adjustment]
    assert_equal "unknown", unknown.breakdown[:file_size_status]
    assert unknown.breakdown[:auto_select_allowed]

    SettingsService.set(:audiobook_min_file_size, "")
    SettingsService.set(:audiobook_max_file_size, "")
    SettingsService.set(:ebook_max_file_size, "1 MB")
    ignored = wind_score(size_bytes: 100)
    assert_equal baseline.total, ignored.total
    assert_nil ignored.breakdown[:file_size_status]
    assert ignored.breakdown[:auto_select_allowed]
  end

  test "non-positive file sizes count as unknown when a minimum is set" do
    SettingsService.set(:audiobook_min_file_size, "50 MB")
    SettingsService.set(:audiobook_max_file_size, "2 GB")
    unknown = wind_score(size_bytes: nil)

    [ 0, -1 ].each do |size_bytes|
      score = wind_score(size_bytes: size_bytes)

      assert_equal unknown.total, score.total, size_bytes
      assert_equal 0, score.breakdown[:file_size_adjustment], size_bytes
      assert_equal "unknown", score.breakdown[:file_size_status], size_bytes
      assert score.breakdown[:auto_select_allowed], size_bytes
    end
  end

  test "a maximum alone does not penalize a smaller ebook" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "20 MB")
    book = Book.create!(title: "The Name of the Rose", author: "Umberto Eco", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    score_for = lambda do |size_bytes|
      ReleaseScorer.score(
        SearchResult.new(
          title: "The Name of the Rose - Umberto Eco English EPUB",
          seeders: 10,
          size_bytes: size_bytes
        ),
        request
      )
    end

    small = score_for.call(2.megabytes)
    large = score_for.call(21.megabytes)

    assert_equal "within", small.breakdown[:file_size_status]
    assert_equal 0, small.breakdown[:file_size_adjustment]
    assert small.breakdown[:auto_select_allowed]
    assert_equal "above_max", large.breakdown[:file_size_status]
    assert_equal ReleaseScorer::FILE_SIZE_OUT_OF_RANGE_PENALTY, large.breakdown[:file_size_adjustment]
    refute large.breakdown[:auto_select_allowed]
    assert_operator large.total, :<, small.total
    %i[title author language format health].each do |component|
      assert_equal small.breakdown[component], large.breakdown[component], component
    end
  end

  test "an oversized preferred ebook loses the full size penalty from its capped score" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [ "epub" ])
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "")
    book = Book.create!(title: "The Name of the Rose", author: "Umberto Eco", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    release = request.search_results.create!(
      guid: "rose-epub-80mb",
      title: "The Name of the Rose - Umberto Eco English EPUB",
      download_url: "http://localhost:5076/getnzb/rose",
      size_bytes: 80.megabytes,
      seeders: nil
    )

    unlimited = release.calculate_score!
    assert_equal 12, unlimited.breakdown[:preference_adjustment]
    assert_equal 100, unlimited.total
    assert_equal 100, release.confidence_score

    SettingsService.set(:ebook_max_file_size, "20 MB")
    limited = release.calculate_score!

    assert_equal "above_max", limited.breakdown[:file_size_status]
    assert_equal ReleaseScorer::FILE_SIZE_OUT_OF_RANGE_PENALTY, release.file_size_adjustment
    assert_equal "Size -40 (too large)", release.file_size_adjustment_label
    assert_equal unlimited.total, limited.total_before_file_size
    assert_equal unlimited.total + release.file_size_adjustment, limited.total
    assert_equal 60, limited.total
    assert_equal 60, release.confidence_score
    refute limited.breakdown[:auto_select_allowed]
  end

  test "does not auto-select a release that adds words to the requested title" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    [
      "Seth Grahame-Smith - [Pride and Prejudice and Zombies 01] - Pride and Prejudice and Zombies and Jane Austen (retail) (epub)",
      "Jane.Austen.&.Pamela.Jane.&.Deborah.Guyol-Pride.and.Prejudice.and.Kitties.(epub)",
      "Jane Austens Pride and Prejudice Sequel Bundle (Linda Berdoll - Mr Darcy Takes a Wife) (epub)",
      "Jane.Austen.-.The.Annotated.Pride.and.Prejudice.-.David.M.Shapard.(epub)",
      "Jane.Austen.-.Pride.and.Prejudice.-.Laura.Wood.(retail).(epub)",
      "Rose Fairbanks - [Jane Austen Reimaginings 09] - The Secrets of Pemberley - A Pride and Prejudice Variation (epub)",
      "Summary of Pride and Prejudice (epub)",
      "Workbook for Pride and Prejudice - Jane Austen (epub)"
    ].each do |release_title|
      score = ReleaseScorer.score(SearchResult.new(title: release_title, seeders: nil, download_url: "http://example.com/book.nzb"), request)

      assert_equal 100, score.breakdown[:title], release_title
      assert_not score.breakdown[:auto_select_allowed], release_title
    end

    [
      "Jane Austen - Pride and Prejudice (epub)",
      "Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB.eBook-NODE",
      "Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB-eBook-NODE",
      "Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB.eBook-NODE.zip",
      "Pride and Prejudice - Austen, Jane [EPUB] [English]",
      "Jane Austen - Pride and Prejudice [MULTI] [EPUB]"
    ].each do |release_title|
      score = ReleaseScorer.score(SearchResult.new(title: release_title, seeders: nil, download_url: "http://example.com/book.nzb"), request)

      assert_equal 100, score.breakdown[:title], release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    group_disguise = ReleaseScorer.score(
      SearchResult.new(
        title: "Jane.Austen.Pride.and.Prejudice.and.Zombies.English.EPUB-ZOMBIES",
        seeders: nil,
        download_url: "http://example.com/book.nzb"
      ),
      request
    )
    assert_equal 100, group_disguise.breakdown[:title]
    assert_not group_disguise.breakdown[:auto_select_allowed]
  end

  test "keeps built-in LibriVox audiobook zip and delimited narrator credits auto-selectable" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    austen = Book.create!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :audiobook)
    austen_request = Request.create!(book: austen, user: @user, status: :pending, language: "en")
    librivox = ReleaseScorer.score(
      SearchResult.new(
        title: "Pride and Prejudice - Jane Austen [AUDIOBOOK ZIP] [English] (2006)",
        seeders: nil,
        download_url: "https://librivox.org/archive.zip"
      ),
      austen_request
    )

    assert_equal 100, librivox.breakdown[:title], librivox.breakdown.inspect
    assert librivox.breakdown[:auto_select_allowed], librivox.breakdown.inspect

    one_file = ReleaseScorer.score(
      SearchResult.new(title: "Pride and Prejudice - Jane Austen - English M4B (One File)", seeders: 25),
      austen_request
    )
    assert_equal 100, one_file.breakdown[:title], one_file.breakdown.inspect
    assert one_file.breakdown[:auto_select_allowed], one_file.breakdown.inspect

    narrator_retelling = ReleaseScorer.score(
      SearchResult.new(
        title: "Pride and Prejudice - Read by Elizabeth Klett - A Modern Retelling [English] - Jane Austen M4B",
        seeders: 25
      ),
      austen_request
    )
    assert_equal 100, narrator_retelling.breakdown[:title], narrator_retelling.breakdown.inspect
    assert_not narrator_retelling.breakdown[:auto_select_allowed], narrator_retelling.breakdown.inspect

    unbracketed_retelling = ReleaseScorer.score(
      SearchResult.new(
        title: "Pride and Prejudice - Jane Austen - Read by Elizabeth Klett Modern Retelling M4B 64kbps [English]",
        seeders: 25
      ),
      austen_request
    )
    assert_not unbracketed_retelling.breakdown[:auto_select_allowed], unbracketed_retelling.breakdown.inspect

    narrator_with_bitrate = ReleaseScorer.score(
      SearchResult.new(
        title: "Pride and Prejudice - Jane Austen (Read by Elizabeth Klett) M4B 64kbps [English]",
        seeders: 25
      ),
      austen_request
    )
    assert narrator_with_bitrate.breakdown[:auto_select_allowed], narrator_with_bitrate.breakdown.inspect

    multi_narrator_book = Book.create!(
      title: "Good Omens",
      author: "Terry Pratchett and Neil Gaiman",
      narrator: "David Tennant",
      book_type: :audiobook
    )
    multi_narrator = ReleaseScorer.score(
      SearchResult.new(
        title: "Good Omens - Terry Pratchett and Neil Gaiman [Narrated by David Tennant and Michael Sheen] English M4B",
        seeders: 25
      ),
      Request.create!(book: multi_narrator_book, user: @user, status: :pending, language: "en")
    )
    assert multi_narrator.breakdown[:auto_select_allowed], multi_narrator.breakdown.inspect

    curly_narrator = ReleaseScorer.score(
      SearchResult.new(
        title: "Pride and Prejudice - Jane Austen [Narrated by Richard O’Brien] English M4B",
        seeders: 25
      ),
      austen_request
    )
    assert curly_narrator.breakdown[:auto_select_allowed], curly_narrator.breakdown.inspect

    [
      "Pride and Prejudice - Jane Austen [Narrated by A.J. Beckles] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by A.J Beckles] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by A.J.Beckles] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by A.J.Beckles.] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by A.Smith] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by A J Beckles] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by A-J Beckles] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by An Nguyen] English M4B"
    ].each do |release_title|
      initialed_narrator = ReleaseScorer.score(
        SearchResult.new(title: release_title, seeders: 25),
        austen_request
      )
      assert initialed_narrator.breakdown[:auto_select_allowed], "#{release_title} #{initialed_narrator.breakdown.inspect}"
    end

    mixed_bracketed_narrator = ReleaseScorer.score(
      SearchResult.new(
        title: "Good Omens - Terry Pratchett and Neil Gaiman [Narrated by David Tennant - A Modern Retelling] English M4B",
        seeders: 25
      ),
      Request.create!(book: multi_narrator_book, user: @user, status: :pending, language: "en")
    )
    assert_not mixed_bracketed_narrator.breakdown[:auto_select_allowed], mixed_bracketed_narrator.breakdown.inspect

    slash_retelling_narrator = ReleaseScorer.score(
      SearchResult.new(
        title: "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett / A Modern Retelling] English M4B",
        seeders: 25
      ),
      austen_request
    )
    assert_not slash_retelling_narrator.breakdown[:auto_select_allowed], slash_retelling_narrator.breakdown.inspect

    punctuated_retelling_narrator = ReleaseScorer.score(
      SearchResult.new(
        title: "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett / Modern Retelling.] English M4B",
        seeders: 25
      ),
      austen_request
    )
    assert_not punctuated_retelling_narrator.breakdown[:auto_select_allowed], punctuated_retelling_narrator.breakdown.inspect

    [
      "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett / A.New.Ending] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett / A.New. Ending] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett / A.New Ending] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett / A.Remix] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett / A.Remix.] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett, A New Ending] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett & A New Ending] English M4B",
      "Pride and Prejudice - Jane Austen [Narrated by Elizabeth Klett-A New Ending] English M4B"
    ].each do |release_title|
      dotted_subtitle_narrator = ReleaseScorer.score(
        SearchResult.new(title: release_title, seeders: 25),
        austen_request
      )
      assert_not dotted_subtitle_narrator.breakdown[:auto_select_allowed], "#{release_title} #{dotted_subtitle_narrator.breakdown.inspect}"
    end

    stored_dl_narrator_book = Book.create!(
      title: "Pride and Prejudice",
      author: "Jane Austen",
      narrator: "DL Jones",
      book_type: :audiobook
    )
    stored_dl_narrator = ReleaseScorer.score(
      SearchResult.new(
        title: "Pride and Prejudice - Jane Austen - Read by DL Jones [English] M4B",
        seeders: 25
      ),
      Request.create!(book: stored_dl_narrator_book, user: @user, status: :pending, language: "en")
    )
    assert stored_dl_narrator.breakdown[:auto_select_allowed], stored_dl_narrator.breakdown.inspect

    hail_mary = Book.create!(title: "Project Hail Mary", author: "Andy Weir", book_type: :audiobook)
    hail_mary_request = Request.create!(book: hail_mary, user: @user, status: :pending, language: "en")
    narrated = ReleaseScorer.score(
      SearchResult.new(title: "Project Hail Mary (Read by Ray Porter) - Andy Weir English M4B", seeders: 25),
      hail_mary_request
    )

    assert_equal 100, narrated.breakdown[:title], narrated.breakdown.inspect
    assert narrated.breakdown[:auto_select_allowed], narrated.breakdown.inspect
  end

  test "keeps a subtitle or series qualifier auto-selectable while rejecting derivative series" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    hail_mary = Book.create!(
      title: "Project Hail Mary: A Novel",
      author: "Andy Weir",
      book_type: :audiobook,
      narrator: "Ray Porter"
    )
    hail_mary_request = Request.create!(book: hail_mary, user: @user, status: :pending, language: "en")
    titled = ReleaseScorer.score(
      SearchResult.new(
        title: "Andy Weir - Project Hail Mary A Novel - Ray Porter English Audiobook M4B",
        seeders: 50
      ),
      hail_mary_request
    )

    assert_equal 100, titled.breakdown[:title], titled.breakdown.inspect
    assert titled.breakdown[:auto_select_allowed], titled.breakdown.inspect

    kings = Book.create!(
      title: "The Way of Kings",
      author: "Brandon Sanderson",
      book_type: :audiobook,
      series: "The Stormlight Archive",
      series_position: "1"
    )
    kings_request = Request.create!(book: kings, user: @user, status: :pending, language: "en")
    series_title = "The Way of Kings (The Stormlight Archive Book 1) - Brandon Sanderson English M4B"
    article_omitted = "The Way of Kings (Stormlight Archive Book 1) - Brandon Sanderson English M4B"
    listed = ReleaseScorer.score(SearchResult.new(title: series_title, seeders: 50), kings_request)
    omitted = ReleaseScorer.score(SearchResult.new(title: article_omitted, seeders: 50), kings_request)

    assert_equal 100, listed.breakdown[:title], listed.breakdown.inspect
    assert listed.breakdown[:auto_select_allowed], listed.breakdown.inspect
    assert_equal 100, omitted.breakdown[:title], omitted.breakdown.inspect
    assert omitted.breakdown[:auto_select_allowed], omitted.breakdown.inspect

    kings.update!(series: nil, series_position: nil)
    unlisted = ReleaseScorer.score(SearchResult.new(title: article_omitted, seeders: 50), kings_request)

    assert_equal 100, unlisted.breakdown[:title], unlisted.breakdown.inspect
    assert_not unlisted.breakdown[:auto_select_allowed], unlisted.breakdown.inspect

    adaptation_series = ReleaseScorer.score(
      SearchResult.new(title: "Pride and Prejudice (Modern Adaptation Book 1) - Jane Austen English EPUB", seeders: 10),
      Request.create!(
        book: Book.create!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :ebook),
        user: @user,
        status: :pending,
        language: "en"
      )
    )
    assert_not adaptation_series.breakdown[:auto_select_allowed]
  end

  test "treats equivalent padded and unpadded comic issue numbers identically for auto-select" do
    comic = Book.create!(
      title: "Saga #54",
      author: "Brian K. Vaughan",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-437-padding",
      issue_number: "54",
      series: "Saga",
      series_position: "54"
    )
    comic_request = Request.create!(book: comic, user: @user, status: :pending, language: "en")

    unpadded = ReleaseScorer.score(
      SearchResult.new(title: "Saga #54 (Digital) (Zone-Empire) English CBZ", seeders: 10),
      comic_request
    )
    padded = ReleaseScorer.score(
      SearchResult.new(title: "Saga #054 (Digital) (Zone-Empire) English CBZ", seeders: 10),
      comic_request
    )

    assert_equal :exact, unpadded.breakdown[:issue_match]
    assert_equal :exact, padded.breakdown[:issue_match]
    assert unpadded.breakdown[:auto_select_allowed], unpadded.breakdown.inspect
    assert padded.breakdown[:auto_select_allowed], padded.breakdown.inspect
  end

  test "does not auto-select single-character CJK continuation titles" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    book = Book.create!(title: "三体", author: "刘慈欣", book_type: :audiobook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "zh")

    continuation = ReleaseScorer.score(
      SearchResult.new(title: "刘慈欣 - 三体 续 [CHS] M4B", seeders: 10),
      request
    )
    original = ReleaseScorer.score(
      SearchResult.new(title: "刘慈欣 - 三体 [CHS] M4B", seeders: 10),
      request
    )

    assert_equal 100, continuation.breakdown[:title]
    assert_not continuation.breakdown[:auto_select_allowed]
    assert_equal 100, original.breakdown[:title]
    assert original.breakdown[:auto_select_allowed]
  end

  test "comic releases ignore ebook and audiobook file size limits" do
    SettingsService.set(:ebook_max_file_size, "1 MB")
    SettingsService.set(:audiobook_max_file_size, "1 MB")
    book = Book.create!(title: "Watchmen", author: "Alan Moore", book_type: :comicbook, series: "Watchmen")
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    release = SearchResult.new(title: "Watchmen - Alan Moore English CBZ", seeders: 20, size_bytes: 80.megabytes)

    limited = ReleaseScorer.score(release, request)
    SettingsService.set(:ebook_max_file_size, "")
    SettingsService.set(:audiobook_max_file_size, "")
    plain = ReleaseScorer.score(release, request)

    assert_equal plain.total, limited.total
    assert_equal plain.breakdown[:auto_select_allowed], limited.breakdown[:auto_select_allowed]
    assert_nil limited.breakdown[:file_size_status]
    assert_equal 0, limited.breakdown[:file_size_adjustment].to_i
  end

  test "does not treat intra-word apostrophes in releases as exact title phrase boundaries" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "The Lighthouse", author: "Jane Example", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    title_score = lambda do |title, for_request = request|
      ReleaseScorer.score(SearchResult.new(title: title, seeders: 10), for_request).breakdown[:title]
    end

    [ "'", "’", "‘", "\u201B", "\u2032", "\u02BC", "\u02BB", "´", "`", "'\u200D", "\u200D'", "'\u200D'" ].each do |apostrophe|
      score = title_score.call("Jane Example - The Lighthouse#{apostrophe}s Wedding (epub)")
      assert_operator score, :<, 100, "apostrophe #{apostrophe.inspect}"
    end

    susan_book = Book.create!(title: "The Lighthouse", author: "Susan Wedding", book_type: :ebook)
    susan_request = Request.create!(book: susan_book, user: @user, status: :pending, language: "en")
    assert_operator title_score.call("The Lighthouse's Wedding English EPUB", susan_request), :<, 100
    assert_operator title_score.call("The Lighthouse'\u200Ds Wedding English EPUB", susan_request), :<, 100
    assert_operator title_score.call("The Lighthouse\u200D's Wedding English EPUB", susan_request), :<, 100
    assert_operator title_score.call("The Lighthouse''s Wedding English EPUB", susan_request), :<, 100
    assert_operator title_score.call("The Lighthouse\uFF07s Wedding [English] (epub)", susan_request), :<, 100
    assert_operator title_score.call("The Lighthouse\uFF40s Wedding [English] (epub)", susan_request), :<, 100
    assert_equal "The Lighthouse - ' ' English EPUB", SequenceMarker.without_author_credit("The Lighthouse - 'S Wedding' English EPUB", author: "Susan Wedding", protected_title: "The Lighthouse")
    assert_equal "' ' The Lighthouse English EPUB", SequenceMarker.without_author_credit("'S Wedding' The Lighthouse English EPUB", author: "Susan Wedding", protected_title: "The Lighthouse")
    assert_equal "  - The Lighthouse English EPUB", SequenceMarker.without_author_credit("S. Wedding - The Lighthouse English EPUB", author: "Susan Wedding", protected_title: "The Lighthouse")

    initial_author_book = Book.create!(title: "The Lighthouse", author: "S Wedding", book_type: :ebook)
    initial_author_request = Request.create!(book: initial_author_book, user: @user, status: :pending, language: "en")
    assert_operator title_score.call("The Lighthouse'\u200Ds Wedding English EPUB", initial_author_request), :<, 100
    assert_operator title_score.call("The Lighthouse\u200D's Wedding English EPUB", initial_author_request), :<, 100
    assert_operator title_score.call("The Lighthouse\uFF07s Wedding [English] (epub)", initial_author_request), :<, 100
    assert_operator title_score.call("The Lighthouse\uFF40s Wedding [English] (epub)", initial_author_request), :<, 100

    assert_operator title_score.call("Jane Example - The Lighthouse's Secret (epub)"), :<, 100
    assert_operator title_score.call("Jane Example - The Lighthouse's (epub)"), :<, 100
    assert_equal 100, title_score.call("Jane Example - The Lighthouse (epub)")
    assert_equal 100, title_score.call("Jane Example - 'The Lighthouse' (epub)")
    assert_equal 100, title_score.call("Jane Example's The Lighthouse (epub)")
    assert_equal 100, title_score.call("Jane Example - The Lighthouse's Wedding - The Lighthouse (epub)")

    short_book = Book.create!(title: "It", author: "Stephen King", book_type: :ebook)
    short_request = Request.create!(book: short_book, user: @user, status: :pending, language: "en")
    assert_operator title_score.call("It's Complicated - Stephen King (epub)", short_request), :<, 100
    assert_equal 100, title_score.call("It - Stephen King (epub)", short_request)

    artagnan_book = Book.create!(title: "Artagnan", author: "Alexandre Dumas", book_type: :ebook)
    artagnan_request = Request.create!(book: artagnan_book, user: @user, status: :pending, language: "en")
    assert_operator title_score.call("D'Artagnan - Alexandre Dumas (epub)", artagnan_request), :<, 100

    henry_book = Book.create!(title: "Henry V", author: "William Shakespeare", book_type: :ebook)
    henry_request = Request.create!(book: henry_book, user: @user, status: :pending, language: "en")
    assert_operator title_score.call("Henry V's Speech - William Shakespeare (epub)", henry_request), :<, 100

    etranger_book = Book.create!(title: "L Etranger", author: "Albert Camus", book_type: :ebook)
    etranger_request = Request.create!(book: etranger_book, user: @user, status: :pending, language: "fr")
    assert_equal 100, title_score.call("L'Étranger - Albert Camus (epub)", etranger_request)
    assert_operator title_score.call("L'Étranger 2 - Albert Camus (epub)", etranger_request), :<, 100

    amour_book = Book.create!(title: "C'est l'amour", author: "Some Author", book_type: :ebook)
    amour_request = Request.create!(book: amour_book, user: @user, status: :pending, language: "fr")
    assert_equal 100, title_score.call("C.est l'amour - Some Author (epub)", amour_request)
  end

  test "title key phrase forms enforce word boundaries and empty or oversized phrase guards" do
    lighthouse = TitleKey.new("The Lighthouse")
    assert_empty lighthouse.phrase_forms.flat_map { |form| form.phrase_matches([], short_title: false) }
    assert_empty lighthouse.phrase_forms.flat_map { |form| form.phrase_matches(%w[the lighthouse extra], short_title: true) }
    assert_empty TitleKey.new("''").phrase_forms

    spinoff = TitleKey.new("The Lighthouse's Wedding")
    assert_equal spinoff.forms, spinoff.phrase_forms.map { |form| form.tokens.join(" ") }
    assert_empty spinoff.phrase_forms.flat_map { |form| form.phrase_matches(%w[the lighthouse], short_title: false) }
    assert_empty spinoff.phrase_forms.flat_map { |form| form.phrase_matches(%w[s wedding], short_title: false) }
    assert_equal [ 3 ], spinoff.phrase_forms.flat_map { |form| form.phrase_matches(%w[the lighthouse s], short_title: false) }
  end

  test "auto-selects real editions with release metadata around the requested title" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    hobbit = Book.create!(title: "The Hobbit", author: "J R R Tolkien", book_type: :ebook, series: nil)
    hobbit_request = Request.create!(book: hobbit, user: @user, status: :pending, language: "en")

    [
      "J R R Tolkien - The Hobbit (75th Anniversay Edition) (retail) (epub)",
      "J R R Tolkien - The Hobbit (75th Anniversary Edition) (retail) (epub)",
      "J R R Tolkien - The Hobbit (illus) (retail) (epub)",
      "J R R Tolkien - The Hobbit (Illustrated by Alan Lee) (retail) (epub)",
      "J R R Tolkien - The Hobbit (1st Edition, Illustrated by Alan Lee) English EPUB",
      "J R R Tolkien - The Hobbit (Illustrated by Alan Lee, 1st Edition) English EPUB",
      "J R R Tolkien - The Hobbit (Illustrated by Alan Lee, Collector's Edition) English EPUB",
      "J R R Tolkien - The Hobbit (Collector's Edition, Illustrated by Alan Lee) English EPUB",
      "J R R Tolkien - The Hobbit (Illustrated by Alan Lee; Collector's Edition) English EPUB",
      "J R R Tolkien - The Hobbit (Illustrated by Alan Lee; 1st Edition) English EPUB",
      "J R R Tolkien - The Hobbit (Illustrated by John St. Clair) English EPUB",
      "J R R Tolkien - The Hobbit (Illustrated by John St. Clair; Collector's Edition) English EPUB",
      "J R R Tolkien - The Hobbit Illustrated by Tove Jansson English EPUB",
      "J R R Tolkien - The Hobbit (Illustrated by John Howe) English EPUB",
      "J R R Tolkien - The Hobbit (Illustrated by John French) English EPUB",
      "J R R Tolkien - The Hobbit English EPUB-NODE-xpost.epub (A Novel)",
      "J R R Tolkien - The Hobbit Illustrated by Alan Lee 2026 English EPUB",
      "J R R Tolkien - The Hobbit (Anniversary Edition) English EPUB",
      "J R R Tolkien - The Hobbit (Deluxe Edition) English EPUB",
      "J R R Tolkien - The Hobbit English EPUB-NODE.epub (retail)",
      "J R R Tolkien - The Hobbit English EPUB-NODE-xpost.epub.zip (retail)",
      "J R R Tolkien - The Hobbit English EPUB-NODE (２０２４)",
      "J R R Tolkien - The Hobbit Illustrated by Agustín de la Peña English EPUB",
      "J.R.R.Tolkien.The.Hobbit.Illustrated.by.Tove.Jansson.2026.RETAiL.EPUB.eBook-NODE",
      "J.R.R.Tolkien.The.Hobbit.Illustrated.by.Dan.Stevens.2026.RETAiL.EPUB.eBook-NODE",
      "J.R.R.Tolkien.The.Hobbit.75th.Anniversary.Edition.2012.RETAiL.EPUB.eBook-NODE",
      "J. R. R. Tolkien - The Hobbit-xpost.epub (retail)",
      "J. R. R. Tolkien - The Hobbit-xpost.epub (Collector's Edition)",
      "J. R. R. Tolkien - The Hobbit-xpost.epub (75th Anniversary Edition)",
      "J R R Tolkien - The Hobbit English-xpost.epub (Illustrated by Alan Lee)",
      "J R R Tolkien - The Hobbit English-xpost.epub (Illustrated by Alan Lee, 75th Anniversary Edition)",
      "J R R Tolkien - The Hobbit English-xpost.epub [Multi]"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: nil, download_url: "http://example.com/book.nzb")
      score = ReleaseScorer.score(result, hobbit_request)

      assert_equal false, ReleaseScorer.extra_title_words?(result, hobbit_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    [
      [ "The Lord of the Rings", "J R R Tolkien - [Lord of the Rings 00] - The Hobbit (retail) (epub)" ],
      [ "Middle Earth", "J R R Tolkien - [Middle Earth 01] - The Hobbit English EPUB-NODE.epub" ],
      [ "Middle Earth", "J R R Tolkien - [Middle Earth 01] - The Hobbit English EPUB-NODE.zip" ],
      [ "Middle Earth", "J R R Tolkien - [Middle Earth 01] - The Hobbit English-xpost.epub" ]
    ].each do |series_name, release_title|
      result = SearchResult.new(
        title: release_title,
        seeders: nil,
        download_url: "http://example.com/book.nzb",
        provider_payload: { "series" => series_name }
      )
      score = ReleaseScorer.score(result, hobbit_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, hobbit_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    austen = Book.create!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :ebook)
    austen_request = Request.create!(book: austen, user: @user, status: :pending, language: "en")

    [
      "Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB.eBook-NODE-xpost",
      "Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB.eBook-NODE-xpost.zip",
      "Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB.eBook-NODE-xpost.epub",
      "Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB.eBook-NODE-xpost.epub [ae4f95443]",
      "Jane.Austen.Pride.and.Prejudice.English.EPUB-NODE-xpost (retail)",
      "\"Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB.eBook-NODE-xpost\"",
      "Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB.eBook-NODE [ae4f95443]",
      "Jane Austen - Pride and Prejudice English EPUB-NODE [ae4f95443] (retail)",
      "Jane Austen - Pride and Prejudice English EPUB-MODERN",
      "Jane Austen - Pride and Prejudice English EPUB-SAGA.zip"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: nil, download_url: "http://example.com/book.nzb")
      score = ReleaseScorer.score(result, austen_request)

      assert_equal false, ReleaseScorer.extra_title_words?(result, austen_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    hobbit.update!(book_type: :audiobook, narrator: "Andy Serkis")
    [
      "[1/3] - \"J. R. R. Tolkien - The Hobbit (1937) [Andy Serkis] [Chaptered].mp3\"",
      "J.R.R.Tolkien-The.Hobbit.Unabr-FLAC.[2020]",
      "J R R Tolkien - The Hobbit (Read by Cliff Robertson) M4B",
      "J R R Tolkien - The Hobbit (Narrated by John Sample) English M4B",
      "J R R Tolkien - The Hobbit (Narrated by María del Carmen de la Fuente) English M4B",
      "J R R Tolkien - The Hobbit [Narrated by An Nguyen and Andy Serkis] English M4B",
      "J R R Tolkien - The Hobbit [Narrated by A.J.Beckles. and Andy Serkis] English M4B",
      "J R R Tolkien - The Hobbit [Narrated by Andy Serkis and John French] English M4B",
      "J R R Tolkien - The Hobbit (Read by John French and Andy Serkis) English M4B",
      "J R R Tolkien - The Hobbit [Narrated by Elizabeth Klett and Andy Serkis] English M4B",
      "J R R Tolkien - The Hobbit [A. R. Serkis] English M4B",
      "J R R Tolkien - The Hobbit [Unabridged] [Andy Serkis] English M4B",
      "J R R Tolkien - The Hobbit [UNABR] English M4B",
      "J R R Tolkien - The Hobbit [Chapters] [128 kbps] English M4B",
      "J R R Tolkien - The Hobbit [Chapters] (１２８ kbps) English M4B",
      "J R R Tolkien - The Hobbit [Chapters] (1 File) English M4B",
      "J R R Tolkien - The Hobbit English-xpost.m4b [Andy Serkis]",
      "J R R Tolkien - The Hobbit English M4B-NODE-xpost.m4b (Unabridged Audiobook)"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, hobbit_request)

      assert_equal false, ReleaseScorer.extra_title_words?(result, hobbit_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    hobbit.update!(narrator: "Andy Serkis")
    recorded_narrator_xpost = SearchResult.new(title: "J R R Tolkien - The Hobbit English-xpost.m4b [Andy Serkis]", seeders: 25)
    recorded_narrator_score = ReleaseScorer.score(recorded_narrator_xpost, hobbit_request)
    assert_equal false, ReleaseScorer.extra_title_words?(recorded_narrator_xpost, hobbit_request)
    assert recorded_narrator_score.breakdown[:auto_select_allowed], recorded_narrator_score.breakdown.inspect

    hobbit.update!(narrator: "Óscar de la Fuente")
    accented_narrator_xpost = SearchResult.new(title: "J R R Tolkien - The Hobbit English-xpost.m4b [Óscar de la Fuente]", seeders: 25)
    accented_narrator_score = ReleaseScorer.score(accented_narrator_xpost, hobbit_request)
    assert_equal false, ReleaseScorer.extra_title_words?(accented_narrator_xpost, hobbit_request)
    assert accented_narrator_score.breakdown[:auto_select_allowed], accented_narrator_score.breakdown.inspect

    hobbit.update!(narrator: "AJ Beckles")
    compact_narrator_xpost = SearchResult.new(title: "J R R Tolkien - The Hobbit English M4B-xpost.m4b [A.J. Beckles]", seeders: 25)
    compact_narrator_score = ReleaseScorer.score(compact_narrator_xpost, hobbit_request)
    assert_equal false, ReleaseScorer.extra_title_words?(compact_narrator_xpost, hobbit_request)
    assert compact_narrator_score.breakdown[:auto_select_allowed], compact_narrator_score.breakdown.inspect

    hobbit.update!(book_type: :ebook, series: "Middle Earth", narrator: nil)
    recorded_series_xpost = SearchResult.new(title: "J R R Tolkien - The Hobbit English-xpost.epub [Middle Earth 01]", seeders: 25)
    recorded_series_score = ReleaseScorer.score(recorded_series_xpost, hobbit_request)
    assert_equal false, ReleaseScorer.extra_title_words?(recorded_series_xpost, hobbit_request)
    assert recorded_series_score.breakdown[:auto_select_allowed], recorded_series_score.breakdown.inspect

    hobbit.update!(book_type: :ebook, series: "MiddleEarth", narrator: nil)
    hyphen_series_xpost = SearchResult.new(title: "J R R Tolkien - The Hobbit English EPUB-xpost.epub [Middle-Earth 02]", seeders: 25)
    hyphen_series_score = ReleaseScorer.score(hyphen_series_xpost, hobbit_request)
    assert_equal false, ReleaseScorer.extra_title_words?(hyphen_series_xpost, hobbit_request)
    assert hyphen_series_score.breakdown[:auto_select_allowed], hyphen_series_score.breakdown.inspect

    caspian = Book.create!(title: "Prince Caspian", author: "C. S. Lewis", book_type: :ebook, series: "Chronicles of Narnia", series_position: "2")
    caspian_request = Request.create!(book: caspian, user: @user, status: :pending, language: "en")
    [
      "C. S. Lewis - Prince Caspian [The Chronicles of Narnia 02] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [The Chronicles of Narnia 02]",
      "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia Book 02]",
      "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Book 2.0]",
      "C. S. Lewis - Prince Caspian English EPUB-NODE.zip [The Chronicles of Narnia 02]"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, caspian_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, caspian_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    [
      "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia] [Volume 8]",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [Volume 8] English EPUB-NODE-xpost.epub",
      "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Volume 8]",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia Book 8] English EPUB-NODE-xpost.epub",
      "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Book 2024]"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, caspian_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, caspian_request), release_title
      refute score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    area51 = Book.create!(title: "Final Report", author: "Anonymous", book_type: :ebook, series: "Area 51", series_position: "2")
    area51_request = Request.create!(book: area51, user: @user, status: :pending, language: "en")
    area51_mismatch = SearchResult.new(title: "Anonymous - Final Report [Area 51 Book 51] English EPUB-xpost.epub", seeders: 25)
    area51_mismatch_score = ReleaseScorer.score(area51_mismatch, area51_request)
    assert_equal true, ReleaseScorer.extra_title_words?(area51_mismatch, area51_request)
    refute area51_mismatch_score.breakdown[:auto_select_allowed], area51_mismatch_score.breakdown.inspect

    area51_match = SearchResult.new(title: "Anonymous - Final Report [Area 51 Book 2] English EPUB-xpost.epub", seeders: 25)
    area51_match_score = ReleaseScorer.score(area51_match, area51_request)
    assert_equal false, ReleaseScorer.extra_title_words?(area51_match, area51_request)
    assert area51_match_score.breakdown[:auto_select_allowed], area51_match_score.breakdown.inspect

    caspian.update!(series_position: "2.5")
    fractional_match = SearchResult.new(title: "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Book 2.5]", seeders: 25)
    fractional_match_score = ReleaseScorer.score(fractional_match, caspian_request)
    assert_equal false, ReleaseScorer.extra_title_words?(fractional_match, caspian_request)
    assert fractional_match_score.breakdown[:auto_select_allowed], fractional_match_score.breakdown.inspect

    fractional_mismatch = SearchResult.new(title: "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Book 2]", seeders: 25)
    fractional_mismatch_score = ReleaseScorer.score(fractional_mismatch, caspian_request)
    assert_equal true, ReleaseScorer.extra_title_words?(fractional_mismatch, caspian_request)
    refute fractional_mismatch_score.breakdown[:auto_select_allowed], fractional_mismatch_score.breakdown.inspect

    hugo = Book.create!(title: "Les Misérables (Collector's Edition)", author: "Victor Hugo", book_type: :ebook)
    hugo_request = Request.create!(book: hugo, user: @user, status: :pending, language: "en")
    hugo_result = SearchResult.new(title: "Victor Hugo - Les Miserables (Collector's Edition) English EPUB", seeders: nil, download_url: "http://example.com/book.nzb")
    hugo_score = ReleaseScorer.score(hugo_result, hugo_request)
    assert_equal false, ReleaseScorer.extra_title_words?(hugo_result, hugo_request)
    assert hugo_score.breakdown[:auto_select_allowed], hugo_score.breakdown.inspect

    [
      "A Tale of [Zip] Vol\"2",
      "A Tale of [MULTI] Vol\"2"
    ].each do |literal_title|
      book = Book.create!(title: literal_title, author: "Jane Austen", book_type: :ebook)
      request = Request.create!(book: book, user: @user, status: :pending, language: "en")
      result = SearchResult.new(title: "Jane Austen - #{literal_title} English EPUB", seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, request), literal_title
      assert score.breakdown[:auto_select_allowed], "#{literal_title} #{score.breakdown.inspect}"
    end

    candide = Book.create!(title: "Candide", author: "Voltaire", book_type: :ebook)
    candide_request = Request.create!(book: candide, user: @user, status: :pending, language: "en")
    candide_result = SearchResult.new(title: "Voltaire - Candide (Illustrated by Voltaire) English EPUB", seeders: 25)
    candide_score = ReleaseScorer.score(candide_result, candide_request)
    assert_equal false, ReleaseScorer.extra_title_words?(candide_result, candide_request)
    assert candide_score.breakdown[:auto_select_allowed], candide_score.breakdown.inspect
    candide_mixed = SearchResult.new(title: "Voltaire - Candide (Illustrated by Alan Lee and Voltaire) English EPUB", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(candide_mixed, candide_request)
    assert_equal false, ReleaseScorer.score(candide_mixed, candide_request).breakdown[:auto_select_allowed]

    american_gods = Book.create!(title: "American Gods", author: "Neil Gaiman", book_type: :audiobook)
    american_gods_request = Request.create!(book: american_gods, user: @user, status: :pending, language: "en")
    full_cast_unabridged = SearchResult.new(title: "Neil Gaiman - American Gods (Narrated by Full Cast) Unabridged English M4B", seeders: 25)
    full_cast_score = ReleaseScorer.score(full_cast_unabridged, american_gods_request)
    assert_equal false, ReleaseScorer.extra_title_words?(full_cast_unabridged, american_gods_request)
    assert full_cast_score.breakdown[:auto_select_allowed], full_cast_score.breakdown.inspect

    christie = Book.create!(title: "And Then There Were None", author: "Agatha Christie", narrator: "Dan Stevens", book_type: :audiobook)
    christie_request = Request.create!(book: christie, user: @user, status: :pending, language: "en")
    dan_stevens = SearchResult.new(title: "Agatha Christie - And Then There Were None [Dan Stevens] English M4B", seeders: 25)
    dan_stevens_score = ReleaseScorer.score(dan_stevens, christie_request)
    assert_equal false, ReleaseScorer.extra_title_words?(dan_stevens, christie_request)
    assert dan_stevens_score.breakdown[:auto_select_allowed], dan_stevens_score.breakdown.inspect

    [
      [ "A Tale of [Zip] IV", "Jane Austen", "Jane Austen - A Tale of [Zip] IV English EPUB" ],
      [ "A Tale of [Zip] O Reilly", "Jane Austen", "Jane Austen - A Tale of [Zip] O'Reilly English EPUB" ],
      [ "A Tale of [Zip] O Reilly", "Jane Austen", "Jane Austen - A Tale of [Zip] O\u02BCReilly English EPUB" ],
      [ "A Tale of [Zip] צה\"ל", "Jane Austen", "Jane Austen - A Tale of [Zip] צה\"ל English EPUB" ],
      [ "A Tale of [Zip] Light\u200Dhouse", "Jane Austen", "Jane Austen - A Tale of [Zip] Light\u200Dhouse English EPUB" ],
      [ "The Hobbit (Collector's Edition) IV", "J R R Tolkien", "J R R Tolkien - The Hobbit (Collector's Edition) IV English EPUB" ],
      [ "The Handbook (21st Edition) Band 2", "Jane Austen", "Jane Austen - The Handbook (21st Edition) Volume 2 English EPUB" ],
      [ "The Handbook (21st Edition) Volume XXI", "Jane Austen", "Jane Austen - The Handbook (21st Edition) Volume XXI English EPUB" ],
      [ "A Tale of [Zip] Band [2]", "Jane Austen", "Jane Austen - A Tale of [Zip] Band [2] English EPUB" ],
      [ "A Tale of [Zip] Part \"Two\"", "Jane Austen", "Jane Austen - A Tale of [Zip] Part \"Two\" English EPUB" ],
      [ "Methods (Collector's Edition) Part \"One\"", "Jane Austen", "Jane Austen - Methods (Collector's Edition) Part \"One\" English EPUB" ],
      [ "A Tale of [Zip] T. C. Boyle", "J. R. R. Tolkien", "J. R. R. Tolkien - A Tale of [Zip] T. C. Boyle English EPUB" ],
      [ "A Tale of [Zip] T. V. Boyle", "J. R. R. Tolkien", "J. R. R. Tolkien - A Tale of [Zip] T. V. Boyle English EPUB" ],
      [ "A Tale of [Zip] T. V. French", "Jane Austen", "Jane Austen - A Tale of [Zip] T. V. French English EPUB" ],
      [ "A Tale of [Zip] Part V B. Boyle", "Jane Austen", "Jane Austen - A Tale of [Zip] Part V B. Boyle English EPUB" ],
      [ "SpiderMan (Collectors Edition)", "Jane Austen", "Jane Austen - Spider-Man (Collectors Edition) English EPUB" ],
      [ "SpiderMan (Collectors Edition)", "Jane Austen", "Jane Austen - Spider.Man (Collectors Edition) English EPUB" ],
      [ "SpiderMan (Collectors Edition)", "Jane Austen", "Jane Austen - Spider:Man (Collectors Edition) English EPUB" ],
      [ "SpiderMan (Collectors Edition)", "Jane Austen", "Jane Austen - Spider\u2011Man (Collectors Edition) English EPUB" ],
      [ "XMen (Collectors Edition)", "Jane Austen", "Jane Austen - X-Men (Collectors Edition) English EPUB" ],
      [ "XMen (Collectors Edition)", "Jane Austen", "Jane Austen - X-Men_(Collectors Edition) English EPUB" ],
      [ "XMen (Collectors Edition)", "Jane Austen", "Jane Austen - X.Men (Collectors Edition) English EPUB" ],
      [ "XMen (Collectors Edition)", "Jane Austen", "Jane Austen - X.Men_(Collectors Edition) English EPUB" ],
      [ "The Handbook Vol. 2 (Collector's Edition)", "Jane Austen", "Jane Austen - The Handbook Volume 2 (Collector's Edition) English EPUB" ]
    ].each do |book_title, author, release_title|
      titled_book = Book.create!(title: book_title, author: author, book_type: :ebook)
      titled_request = Request.create!(book: titled_book, user: @user, status: :pending, language: "en")
      titled_result = SearchResult.new(title: release_title, seeders: nil, download_url: "http://example.com/book.nzb")
      titled_score = ReleaseScorer.score(titled_result, titled_request)

      assert_equal false, ReleaseScorer.extra_title_words?(titled_result, titled_request), release_title
      assert titled_score.breakdown[:auto_select_allowed], "#{release_title} #{titled_score.breakdown.inspect}"
    end
  end

  test "rejects derivative editions and adversarial title extensions" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    austen_ebook = Book.create!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :ebook)
    austen_ebook_request = Request.create!(book: austen_ebook, user: @user, status: :pending, language: "en")
    hobbit_ebook = Book.create!(title: "The Hobbit", author: "J R R Tolkien", book_type: :ebook)
    hobbit_ebook_request = Request.create!(book: hobbit_ebook, user: @user, status: :pending, language: "en")
    hobbit_audiobook = Book.create!(title: "The Hobbit", author: "J R R Tolkien", book_type: :audiobook)
    hobbit_audiobook_request = Request.create!(book: hobbit_audiobook, user: @user, status: :pending, language: "en")
    hobbit_with_narrator = Book.create!(title: "The Hobbit", author: "J R R Tolkien", narrator: "Andy Serkis", book_type: :audiobook)
    hobbit_with_narrator_request = Request.create!(book: hobbit_with_narrator, user: @user, status: :pending, language: "en")
    hobbit_with_series = Book.create!(title: "The Hobbit", author: "J R R Tolkien", series: "Middle-earth", book_type: :ebook)
    hobbit_with_series_request = Request.create!(book: hobbit_with_series, user: @user, status: :pending, language: "en")
    illustrated_prefix_book = Book.create!(title: "Illustrated By", author: "Jane Austen", book_type: :ebook)
    illustrated_prefix_request = Request.create!(book: illustrated_prefix_book, user: @user, status: :pending, language: "en")

    {
      austen_ebook_request => [
        "Rose Fairbanks - [Jane Austen Reimaginings 09] - The Secrets of Pemberley - A Pride and Prejudice Variation (epub)",
        "Jane.Austen.-.The.Annotated.Pride.and.Prejudice.-.David.M.Shapard.(epub)",
        "Pride and Prejudice (Annotated Edition) - Jane Austen (epub)",
        "Pride and Prejudice (2nd Zombies Edition) - Jane Austen (epub)",
        "Jane Austen - [Box Set 01] - Pride and Prejudice English EPUB",
        "Jane Austen - Pride and Prejudice [Bonus Stories 01] English EPUB",
        "Jane Austen - Pride and Prejudice [A New Ending 01] English EPUB",
        "Jane Austen - Pride and Prejudice [and Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice and [Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice and [Pride and Prejudice] [Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice and-xpost.epub [Pride and Prejudice] [Zombies 01]",
        "Jane Austen - Pride and Prejudice and [MULTI] [Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice and-xpost.epub [MULTI] [Zombies 01]",
        "Jane Austen - Pride and Prejudice and [MULTI]-xpost.epub [Zombies 01]",
        "Jane Austen - Pride and Prejudice and EPUB-NODE-xpost.epub [Zombies 01]",
        "Jane Austen - Pride and Prejudice and ([Zombies 01]) English EPUB",
        "Jane Austen - Pride and Prejudice and (retail) [Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice and [Retail 01] [Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice and The [Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice and A [Zombie Apocalypse 01] English EPUB",
        "Jane Austen - Pride and Prejudice and-[Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice and:[Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice and\u2014[Zombies 01] English EPUB",
        "Jane.Austen.Pride.and.Prejudice.and.[Zombies 01].English.EPUB",
        "Jane Austen - Pride and Prejudice and #{" " * 40}[Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice & [Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice (retail) × [Zombies 01] English EPUB",
        "Jane Austen - Pride and Prejudice (retail) ×-xpost.epub [Zombies 01]",
        "Jane Austen - Pride and Prejudice English EPUB [dramatizededition 01]",
        "Jane Austen - Pride and Prejudice English EPUB [DRAMATIZEDEDITION 01]",
        "Jane Austen - Pride and Prejudice [Zombies Comics 01] English EPUB",
        "Jane Austen - Pride and Prejudice [Zombies Edition 01] English EPUB",
        "Jane Austen - Pride and Prejudice English-xpost.epub [Zombies Edition 01]",
        "Jane Austen - Pride and Prejudice English EPUB-Comics-xpost (retail)",
        "Jane Austen - Pride and Prejudice [Illustrated Comics] English EPUB",
        "Jane Austen - Pride and Prejudice [Dramatised Edition 01] English EPUB",
        "Jane Austen - [Jane Austen Reimaginings 09] - Pride and Prejudice (epub)",
        "Jane Austen - [Pride and Prejudice and Zombies 01] - Pride and Prejudice (epub)",
        "Jane Austen - Pride and Prejudice (Illustrated by Jane Doe and Zombies) English EPUB",
        "Jane Austen - Pride and Prejudice (Illustrated by Jane Doe and Box Set) English EPUB",
        "Jane Austen - Pride and Prejudice (Illustrated by Jane Doe and Bonus Stories) English EPUB",
        "Jane Austen - Pride and Prejudice (Illustrated by Jane Doe and Fan Fiction) English EPUB",
        "Jane Austen - Pride and Prejudice (Illustrated by Jane Doe and Condensed Text) English EPUB",
        "Jane Austen - Pride and Prejudice (Illustrated by Jane Doe-Zombies) English EPUB",
        "Jane.Austen.Pride.and.Prejudice.Illustrated.by.Jane.Doe.Zombies.English.EPUB",
        "Jane.Austen.Pride.and.Prejudice.Illustrated.by.Jane.Doe-Zombies.English.EPUB",
        "Jane Austen - Pride and Prejudice Illustrated by Alan Lee [Collector's Edition] Zombies English EPUB",
        "Jane Austen - Pride and Prejudice English EPUB-Retelling (retail)",
        "Jane Austen - Pride and Prejudice English EPUB-Companion (retail)",
        "Jane Austen - Pride and Prejudice English EPUB-NODE (retail)",
        "Jane Austen - Pride and Prejudice [ae4f95443] English EPUB-NODE (retail)",
        "Jane Austen - Pride and Prejudice English EPUB-ZOMBIES (retail)",
        "Jane Austen - EPUB-ZOMBIES [Pride and Prejudice] (English) (retail)",
        "Jane.Austen.Pride.and.Prejudice.and.Zombies.English.EPUB-ZOMBIES-xpost",
        "Jane Austen - Pride and Prejudice [facade] (epub)"
      ],
      illustrated_prefix_request => [
        "Jane Austen - Illustrated By Jane Doe English EPUB"
      ],
      hobbit_ebook_request => [
        "J R R Tolkien - The History of The Hobbit John D Rateliff (retail) (epub)",
        "J R R Tolkien - Cliff Notes The Hobbit and LoTR (epub)",
        "The Hobbit (75th Anniversary Annotated Edition) - J R R Tolkien (epub)",
        "J R R Tolkien - The Hobbit [Andy Serkis] (retail) (epub)",
        "J R R Tolkien - The Hobbit [Adapted Edition 01] English EPUB",
        "J R R Tolkien - The Hobbit [Reimagined Edition 01] English EPUB",
        "J R R Tolkien - The Hobbit [Sound Track 01] English EPUB",
        "J R R Tolkien - The Hobbit [The Musical 01] English EPUB",
        "J R R Tolkien - The Hobbit [Illustrated Screenplays 01] English EPUB",
        "J R R Tolkien - The Hobbit [StudyGuide 01] English EPUB",
        "J R R Tolkien - The Hobbit English EPUB-StudyGuide-xpost (retail)",
        "J R R Tolkien - The Hobbit [Middle Earth Graphic Novels 01] English EPUB",
        "J R R Tolkien - The Hobbit [Audio Plays 01] English EPUB",
        "J R R Tolkien - The Hobbit [Re-Telling 01] English EPUB",
        "J R R Tolkien - The Hobbit [Re-Told Edition 01] English EPUB",
        "J R R Tolkien - The Hobbit [Spin-Off 01] English EPUB",
        "J.R.R.Tolkien.The.Hobbit.Illustrated.Graphic.Novel.English.EPUB",
        "J R R Tolkien - The Hobbit English EPUB-GraphicNovel-xpost (retail)",
        "J R R Tolkien - The Hobbit (Illustrated by Motion Picture) English EPUB",
        "J R R Tolkien - The Hobbit (Illustrated by Movie Script) English EPUB",
        "J R R Tolkien - The Hobbit Illustrated by Movie Script English EPUB",
        "J R R Tolkien - The Hobbit - Illustrated by Tove Jansson - A Modern Retelling (epub)",
        "J R R Tolkien - The Hobbit - Illustrated by Tove Jansson Modern Retelling (epub)",
        "J R R Tolkien - The Hobbit [Piano Sheet Music 01] English EPUB",
        "J R R Tolkien - The Hobbit English-xpost.epub [Piano Sheet Music 01]",
        "J R R Tolkien - The Hobbit [Plot Synopsis 01] English EPUB",
        "J R R Tolkien - The Hobbit [PlotSynopsis 01] English EPUB",
        "J R R Tolkien - The Hobbit [Critical Essays 01] English EPUB",
        "J R R Tolkien - The Hobbit [CriticalEssays 01] English EPUB",
        "J R R Tolkien - The Hobbit English EPUB-PlotSynopsis.epub (retail)",
        "J R R Tolkien - The Hobbit English EPUB-ADAPTED2024-xpost.epub (retail)",
        "J R R Tolkien - The Hobbit [FANFICTIONADAPTATION 01] English EPUB",
        "J R R Tolkien - The Hobbit [RADIORETOLD 01] English EPUB",
        "J R R Tolkien - The Hobbit [Chapter 01] English EPUB",
        "J R R Tolkien - The Hobbit English-xpost.epub [Chapters 01]",
        "J R R Tolkien - The Hobbit English-xpost.epub [Chapters 01-03]",
        "J R R Tolkien - The Hobbit English-xpost.epub [Chapters 0001]",
        "J R R Tolkien - The Hobbit English EPUB-xpost.epub [Chapters] [0001]",
        "J R R Tolkien - The Hobbit English EPUB-xpost.epub [Chapters [0001]]",
        "J R R Tolkien - The Hobbit English EPUB-xpost.epub [Volume 2]",
        "J R R Tolkien - The Hobbit English EPUB-xpost.epub [Book 2]",
        "J R R Tolkien - The Hobbit English EPUB-xpost.epub [Part 2]",
        "J R R Tolkien - The Hobbit English EPUB-xpost.epub [#2]",
        "J R R Tolkien - The Hobbit English EPUB-xpost.epub [0002]",
        "J R R Tolkien - The Hobbit English EPUB-NODE.zip [Volume 2]",
        "J R R Tolkien - The Hobbit English EPUB-SAMPLECHAPTER-xpost.epub (retail)",
        "J R R Tolkien - The Hobbit English EPUB-SampleChapter-xpost.epub (retail)",
        "J R R Tolkien - The Hobbit English EPUB-RADIOBROADCAST-xpost.epub",
        "J R R Tolkien - The Hobbit [RADIOBROADCAST 01] English EPUB",
        "J R R Tolkien - The Hobbit English EPUB-STAGEPERFORMANCE-xpost.epub",
        "J R R Tolkien - The Hobbit [Illustrated by Alan Lee] [Volume 2] English EPUB",
        "J R R Tolkien - The Hobbit [Illustrated by Alan Lee] [#2] English EPUB",
        "J R R Tolkien - The Hobbit [Middle Earth 01] [Volume 2] English EPUB-xpost.epub",
        "J R R Tolkien - The Hobbit (Anniversary Special) English EPUB",
        "J R R Tolkien - The Hobbit (75th Anniversary Special) English EPUB",
        "J R R Tolkien - The Hobbit English EPUB-StudyGuide.epub (retail)",
        "J R R Tolkien - The Hobbit and EPUB-NODE.epub [Middle Earth 01]",
        "J R R Tolkien - The Hobbit and-xpost.epub [Middle Earth 01]",
        "J R R Tolkien - The Hobbit ＋ [Zombies 01] English EPUB",
        "J R R Tolkien - The Hobbit (Illustrated by Alan Lee & Zombies) English EPUB",
        "J R R Tolkien - The Hobbit (Illustrated by Alan Lee, Zombies) English EPUB"
      ],
      hobbit_with_series_request => [
        "J R R Tolkien - [Other Series 01] - The Hobbit (retail) (epub)"
      ],
      hobbit_audiobook_request => [
        "J R R Tolkien - The Hobbit [Box Set] English M4B",
        "J R R Tolkien - The Hobbit [Dramatized Version 01] English M4B",
        "J R R Tolkien - The Hobbit [Dramatization 01] English M4B",
        "J R R Tolkien - The Hobbit [Movie Script] English M4B",
        "J R R Tolkien - The Hobbit [Sound Track] English M4B",
        "J R R Tolkien - The Hobbit [Original Musical] English M4B",
        "J R R Tolkien - The Hobbit [Original Score] English M4B",
        "J R R Tolkien - The Hobbit [Original Songs] English M4B",
        "J R R Tolkien - The Hobbit [Hobbit Re-Telling] English M4B",
        "J R R Tolkien - The Hobbit & [Zombie Apocalypse] English M4B",
        "J R R Tolkien - The Hobbit [GraphicNovel Zombies] English M4B",
        "J R R Tolkien - The Hobbit [RadioDrama 01] English M4B",
        "J R R Tolkien - The Hobbit [AudioPlay 01] English M4B",
        "J R R Tolkien - The Hobbit [GraphicAudio 01] English M4B",
        "J R R Tolkien - The Hobbit English M4B [Graphic Audiobooks 01]",
        "J R R Tolkien - The Hobbit English M4B [Graphic Audiobook Productions 01]",
        "J R R Tolkien - The Hobbit English M4B [Stage Production]",
        "J R R Tolkien - The Hobbit English M4B [Stage Production 01]",
        "J R R Tolkien - The Hobbit English M4B [Stage Recording 01]",
        "J R R Tolkien - The Hobbit English-xpost.m4b [Graphic Audio 01]",
        "J R R Tolkien - The Hobbit English-xpost.m4b [Graphic-Audio 01]",
        "J R R Tolkien - The Hobbit English M4B [Audio Theatre 01]",
        "J R R Tolkien - The Hobbit English M4B [Audio Theater 01]",
        "J R R Tolkien - The Hobbit English M4B-GraphicAudio-xpost (retail)",
        "J R R Tolkien - The Hobbit English M4B-GRAPHICAUDIO2024-xpost.m4b (retail)",
        "J R R Tolkien - The Hobbit English M4B-AUDIOADAPTED2024-xpost.m4b (retail)",
        "J R R Tolkien - The Hobbit English M4B-AUDIODRAMACD-xpost.m4b (retail)",
        "J R R Tolkien - The Hobbit [ADAPTEDAUDIOEDITION 01] English M4B",
        "J R R Tolkien - The Hobbit [Extract Only] English M4B",
        "J R R Tolkien - The Hobbit [Selected Chapters 01] English M4B",
        "J R R Tolkien - The Hobbit [Chapter 01] English M4B",
        "J R R Tolkien - The Hobbit [Chapters 01] English M4B",
        "J R R Tolkien - The Hobbit English M4B-xpost.m4b [Chapters 01-03]",
        "J R R Tolkien - The Hobbit English M4B-xpost.m4b [Chapters] [0001]",
        "J R R Tolkien - The Hobbit English M4B-xpost.m4b [Part 2]",
        "J R R Tolkien - The Hobbit English M4B-RADIOEDIT-xpost.m4b (retail)",
        "J R R Tolkien - The Hobbit English M4B-RadioEdit-xpost.m4b (retail)",
        "J R R Tolkien - The Hobbit and [The Hobbit] [Zombie Apocalypse] English M4B",
        "J R R Tolkien - The Hobbit [Abridged] [Andy Serkis] English M4B",
        "J R R Tolkien - The Hobbit [Abridged Edition] [Andy Serkis] English M4B",
        "J R R Tolkien - The Hobbit [Abridged] English M4B-NODE-xpost.m4b",
        "J R R Tolkien - The Hobbit English M4B-Abridged-xpost.m4b",
        "J R R Tolkien - The Hobbit_Abridged_English_M4B-NODE-xpost.m4b",
        "J R R Tolkien - The Hobbit [Abridged] English M4B [ae4f95443]",
        "J R R Tolkien - The Hobbit ＆ [Andy Serkis] English M4B",
        "J R R Tolkien - The Hobbit [ABR] English M4B",
        "J R R Tolkien - The Hobbit English M4B-NODE-xpost.m4b [ABR]",
        "J R R Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Abridged]",
        "J R R Tolkien - The Hobbit [Director's Cut] English M4B",
        "J R R Tolkien - The Hobbit [Director’s Cut] English M4B",
        "J R R Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Director's Cut]",
        "J R R Tolkien - The Hobbit [John French] English M4B",
        "J R R Tolkien - The Hobbit and [Book II] [Zombies 01] English M4B",
        "J R R Tolkien - The Hobbit and [IV] [Zombies 01] English M4B",
        "J R R Tolkien - The Hobbit [AUDIOADAPTATION 01] English M4B",
        "J R R Tolkien - The Hobbit [Audio Adaptation 01] English M4B",
        "J R R Tolkien - The Hobbit [AudioPlay John] English M4B",
        "J R R Tolkien - The Hobbit English M4B-AudioPlay-xpost (retail)",
        "J R R Tolkien - The Hobbit English-xpost.m4b [Narrated by RadioDrama]",
        "J R R Tolkien - The Hobbit English M4B-xpost [Narrated by Stage Performance]",
        "J R R Tolkien - The Hobbit English M4B-xpost [Narrated by Original Screenplay]",
        "J R R Tolkien - The Hobbit [Narrated by Andy Serkis and Sir Ian McKellen Reimagined] English M4B",
        "J R R Tolkien - The Hobbit [Narrated by Andy Serkis and Sir Ian McKellen Adapted] English M4B",
        "J R R Tolkien - The Hobbit [Narrated by Full Cast Reimagined] Unabridged English M4B",
        "J R R Tolkien - The Hobbit English M4B-GraphicAudio-xpost.m4b [Andy Serkis]",
        "J R R Tolkien - The Hobbit English M4B-GraphicAudio.m4b [Andy Serkis]",
        "J R R Tolkien - The Hobbit [Plot Synopsis] English M4B",
        "J R R Tolkien - The Hobbit [PlotSynopsis Highlights] English M4B",
        "J R R Tolkien - The Hobbit [Critical Essays] English M4B",
        "J R R Tolkien - The Hobbit [Narrated by Elizabeth Klett and Rob Inglis A New Ending] English M4B",
        "J R R Tolkien - The Hobbit [Narrated by Elizabeth Klett and Rob Inglis Alternate Ending] English M4B",
        "J R R Tolkien - The Hobbit [Narrated by Elizabeth Klett and Rob Inglis and Zombies] English M4B",
        "J R R Tolkien - The Hobbit English M4B-xpost.m4b [Narrated by Elizabeth Klett and Rob Inglis and Zombies]",
        "J R R Tolkien - The Hobbit [Narrated by Elizabeth Klett and Dramatization] English M4B",
        "J R R Tolkien - The Hobbit [Narrated by Elizabeth Klett and Abbreviated] English M4B",
        "J R R Tolkien - The Hobbit [Narrated by Elizabeth Klett and Part II] English M4B",
        "J R R Tolkien - The Hobbit [Narrated by Elizabeth Klett and The Curse of Smaug] English M4B",
        "J R R Tolkien - The Hobbit [Narrated by Elizabeth Klett and Zombies Attack at Night] English M4B",
        "J R R Tolkien - The Hobbit English M4B-xpost.m4b [Narrated by Elizabeth Klett and Rob Inglis A New Ending]",
        "J R R Tolkien - The Hobbit (unabridged) × [Zombie Apocalypse] English M4B",
        "J R R Tolkien - The Hobbit (unabridged) ×-xpost.m4b [Zombie Apocalypse]",
        "J R R Tolkien - The Hobbit [Dramatizededition Highlights] English M4B",
        "J R R Tolkien - The Hobbit (Anniversary Special) English M4B",
        "J R R Tolkien - The Hobbit (Narrated by Full Cast) English M4B",
        "J R R Tolkien - The Hobbit (Narrated by Full Cast Drama) Unabridged English M4B",
        "J R R Tolkien - The Hobbit [Full Cast] Unabridged English M4B",
        "J R R Tolkien - The Hobbit [DAN Stevens] English M4B",
        "J R R Tolkien - The Hobbit [StudyGuide John] English M4B",
        "J R R Tolkien - The Hobbit [Modern Retelling] M4B",
        "J R R Tolkien - The Hobbit [Study Guide] M4B",
        "J R R Tolkien - The Hobbit [A New Ending] M4B",
        "J R R Tolkien - The Hobbit [Andy Serkis] [Bonus Stories] M4B",
        "J R R Tolkien - The Hobbit [Elizabeth Klett.Zombies] M4B",
        "J R R Tolkien - The Hobbit (Read by Rob Inglis) [Evil Twin] M4B",
        "J R R Tolkien - The Hobbit and [Evil Twin] M4B"
      ],
      hobbit_with_narrator_request => [
        "J R R Tolkien - The Hobbit [Evil Twin] English M4B",
        "J R R Tolkien - The Hobbit and [Andy Serkis] [Zombies 01] English M4B",
        "J R R Tolkien - The Hobbit & [Andy Serkis] [Zombies 01] English M4B",
        "J R R Tolkien - The Hobbit and [Andy Serkis]-xpost.m4b [Zombies 01]"
      ]
    }.each do |request, release_titles|
      release_titles.each do |release_title|
        result = SearchResult.new(title: release_title, seeders: nil, download_url: "http://example.com/book.nzb")
        score = ReleaseScorer.score(result, request)

        assert_equal true, ReleaseScorer.extra_title_words?(result, request), release_title
        refute score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
      end
    end

    hobbit_es = Book.create!(title: "El hobbit", author: "J R R Tolkien", book_type: :audiobook)
    hobbit_es_request = Request.create!(book: hobbit_es, user: @user, status: :pending, language: "es")
    [
      "J R R Tolkien - El hobbit [Adaptación Radiofónica] Español M4B",
      "J R R Tolkien - El hobbit [Adaptación Radiofónica 01] Español M4B"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, hobbit_es_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, hobbit_es_request), release_title
      refute score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "metadata acceptance and rejection stays consistent across wrapper boundaries" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", book_type: :ebook)
    ebook_request = Request.create!(book: ebook, user: @user, status: :pending, language: "en")
    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Andy Serkis", book_type: :audiobook)
    audiobook_request = Request.create!(book: audiobook, user: @user, status: :pending, language: "en")

    [
      [ ebook_request, "epub", "[Middle Earth 01]", false ],
      [ ebook_request, "epub", "[Multi]", false ],
      [ ebook_request, "epub", "(75th Anniversary Edition)", false ],
      [ ebook_request, "epub", "(Collector's Edition)", false ],
      [ ebook_request, "epub", "(Illustrated by Alan Lee)", false ],
      [ ebook_request, "epub", "(Illustrated by Alan Lee and J R R Tolkien)", true ],
      [ ebook_request, "epub", "(Illustrated by Alan Lee, 75th Anniversary Edition)", false ],
      [ ebook_request, "epub", "[Piano Sheet Music 01]", true ],
      [ ebook_request, "epub", "[Zombies Edition 01]", true ],
      [ ebook_request, "epub", "(Stormlight Archive Book 1)", true ],
      [ ebook_request, "epub", "[Andy Serkis]", true ],
      [ audiobook_request, "m4b", "[Andy Serkis]", false ],
      [ audiobook_request, "m4b", "[Dan Stevens]", true ],
      [ audiobook_request, "m4b", "[Multi-File]", false ],
      [ audiobook_request, "m4b", "[Single File]", false ],
      [ audiobook_request, "m4b", "[Narrated by Stage Performance]", true ],
      [ audiobook_request, "m4b", "[Narrated by Original Screenplay]", true ],
      [ audiobook_request, "m4b", "[Graphic Audio 01]", true ],
      [ audiobook_request, "m4b", "[Graphic Audiobooks 01]", true ],
      [ audiobook_request, "m4b", "[Stage Production 01]", true ],
      [ audiobook_request, "m4b", "[DAN Stevens]", true ]
    ].each do |request, ext, tag, expected_extra|
      before_wrapper = "J R R Tolkien - The Hobbit #{tag} English-xpost.#{ext}"
      after_wrapper = "J R R Tolkien - The Hobbit English-xpost.#{ext} #{tag}"

      [ before_wrapper, after_wrapper ].each do |release_title|
        result = SearchResult.new(title: release_title, seeders: 25)
        score = ReleaseScorer.score(result, request)
        assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
        assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
      end
    end

    [
      "J R R Tolkien - The Hobbit [Andy Serkis] English M4B-NODE-xpost.m4b",
      "J R R Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Andy Serkis]",
      "J R R Tolkien - The Hobbit English M4B-NODE-xpost [Andy Serkis]",
      "J R R Tolkien - The Hobbit English M4B-NODE.m4b [Andy Serkis]"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, audiobook_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, audiobook_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    [
      [ "NODE", false ],
      [ "DELUXE", false ],
      [ "ANNIVERSARY", false ],
      [ "COLLECTOR", false ],
      [ "KINDLE", false ],
      [ "StudyGuide", true ],
      [ "SAMPLECHAPTER", true ],
      [ "ADAPTED2024", true ]
    ].each do |group_name, expected_extra|
      [
        "J R R Tolkien - The Hobbit English EPUB-#{group_name}",
        "J R R Tolkien - The Hobbit English EPUB-#{group_name}.zip",
        "J R R Tolkien - The Hobbit English EPUB-#{group_name}-xpost.epub (retail)",
        "J R R Tolkien - The Hobbit English EPUB-#{group_name} [ae4f95443] (retail)"
      ].each do |release_title|
        result = SearchResult.new(title: release_title, seeders: 25)
        score = ReleaseScorer.score(result, ebook_request)
        assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, ebook_request), release_title
        assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
      end
    end
  end

  test "preserves recognized audiobook bitrate cues when stripping wrappers" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    audiobook_request = Request.create!(book: audiobook, user: @user, status: :pending, language: "en")
    ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    ebook_request = Request.create!(book: ebook, user: @user, status: :pending, language: "en")

    [
      "J R R Tolkien - The Hobbit English 64.m4b",
      "J R R Tolkien - The Hobbit English 128.mp3",
      "J R R Tolkien - The Hobbit English 64 M4B-NODE.zip",
      "J R R Tolkien - The Hobbit English 64 M4B-NODE-xpost.m4b",
      "J R R Tolkien - The Hobbit English 64.m4b.zip",
      "J R R Tolkien - The Hobbit English 64.m4b [Unabridged]",
      "J. R. R. Tolkien - The Hobbit English \u0666\u0664.m4b",
      "J. R. R. Tolkien - The Hobbit English 64 retail M4B-NODE.zip",
      "J. R. R. Tolkien - The Hobbit English 64.m4b-xpost"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, audiobook_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, audiobook_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    [
      [ ebook_request, "J R R Tolkien - The Hobbit English 64.epub" ],
      [ audiobook_request, "J R R Tolkien - The Hobbit English 2 M4B-NODE.zip" ],
      [ audiobook_request, "J. R. R. Tolkien - The Hobbit English 2 retail M4B-NODE.zip" ],
      [ ebook_request, "J. R. R. Tolkien - The Hobbit English 64 retail EPUB-NODE.zip" ]
    ].each do |request, release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, request), release_title
      refute score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "blocks explicit abridgment markers inside narrator credits across wrappers" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    audiobook_request = Request.create!(book: audiobook, user: @user, status: :pending, language: "en")

    [
      "J R R Tolkien - The Hobbit [Narrated by Andy Serkis Abridged] English M4B-NODE-xpost.m4b",
      "J R R Tolkien - The Hobbit [Narrated by Andy Serkis ABR] English M4B-NODE-xpost.m4b",
      "J R R Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Andy Serkis Abridged]",
      "J R R Tolkien - The Hobbit [Narrated by Andy Serkis Abridged] English M4B [ae4f95443]",
      "J R R Tolkien - The Hobbit [Narrated by Andy Serkis Abridged] English M4B",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [Abridged] English M4B",
      "J. R. R. Tolkien - The Hobbit 2nd Edition Abridged English M4B",
      "J. R. R. Tolkien - The Hobbit (Collector's Edition) [Abridged] English M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 01] [Abridged] English M4B",
      "J. R. R. Tolkien - The Hobbit [Illustrated] [Abridged] English M4B",
      "J. R. R. Tolkien - The Hobbit [Narrated by A. J. Beckles and J. R. Smith] [Abridged] English M4B",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [A-bridged] English M4B",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [A\u200Dbridged] English M4B"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, audiobook_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, audiobook_request), release_title
      refute score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    [
      "J R R Tolkien - The Hobbit [Narrated by Andy Serkis Unabridged] English M4B-NODE-xpost.m4b",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [Unabridged] English M4B",
      "J. R. R. Tolkien - The Hobbit 2nd Edition Unabridged English M4B",
      "J. R. R. Tolkien - The Hobbit [Narrated by A. J. Beckles and J. R. Smith] [Unabridged] English M4B",
      "J. R. R. Tolkien - The Hobbit [Illustrated] [Unabridged] English M4B",
      "J. R. R. Tolkien - The Hobbit [Abridged] [DL] English M4B",
      "J. R. R. Tolkien - The Hobbit [onefile] [Abridged] English M4B"
    ].each do |release_title|
      unabridged = SearchResult.new(title: release_title, seeders: 25)
      unabridged_score = ReleaseScorer.score(unabridged, audiobook_request)
      assert_equal false, ReleaseScorer.extra_title_words?(unabridged, audiobook_request), release_title
      assert unabridged_score.breakdown[:auto_select_allowed], "#{release_title} #{unabridged_score.breakdown.inspect}"
    end
  end

  test "validates consecutive and non-ascii recorded series positions across wrapper placements" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    caspian = Book.create!(
      title: "Prince Caspian",
      author: "C. S. Lewis",
      book_type: :ebook,
      series: "Chronicles of Narnia",
      series_position: "2"
    )
    caspian_request = Request.create!(book: caspian, user: @user, status: :pending, language: "en")

    [
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [Volume 2] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia] [Volume 2]",
      "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia II]",
      "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia ٢]",
      "C. S. Lewis - Prince Caspian Chronicles of Narnia 2 English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [2] [retail] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2] [9780141182803] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2] [0064471055] English EPUB-xpost.epub"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, caspian_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, caspian_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    [
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2] [Volume 8] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [Volume 2] [Volume 8] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2] [Unabridged] [Volume 8] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [2] [retail] [8] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [2] [English] [8] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [2] [] [8] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian Chronicles of Narnia 8 English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2] [0000000008] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2] [0000000000008] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia 2] [Volume 8]",
      "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia] [Volume 2] [Volume 8]",
      "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia VIII]",
      "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia ٨]",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia VIII] English EPUB-xpost.epub",
      "C. S. Lewis - Prince Caspian [Chronicles of Narnia ٨] English EPUB-xpost.epub"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, caspian_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, caspian_request), release_title
      refute score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    ww2 = Book.create!(
      title: "The Battle",
      author: "Jane Author",
      book_type: :ebook,
      series: "World War II",
      series_position: "5"
    )
    ww2_request = Request.create!(book: ww2, user: @user, status: :pending, language: "en")
    [
      [ "Jane Author - The Battle [World War II 5] English EPUB-xpost.epub", false ],
      [ "Jane Author - The Battle English EPUB-xpost.epub [World War II V]", false ],
      [ "Jane Author - The Battle English EPUB-xpost.epub [World War II] [Volume 5]", false ],
      [ "Jane Author - The Battle English EPUB-xpost.epub [World War II VIII]", true ],
      [ "Jane Author - The Battle English EPUB-xpost.epub [World War II] [Volume 8]", true ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, ww2_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, ww2_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    caspian_audio = Book.create!(
      title: "Prince Caspian",
      author: "C. S. Lewis",
      book_type: :audiobook,
      series: "Chronicles of Narnia",
      series_position: "2",
      narrator: "V. E. Schwab"
    )
    caspian_audio_request = Request.create!(book: caspian_audio, user: @user, status: :pending, language: "en")
    [
      [ "C. S. Lewis - Prince Caspian English M4B-NODE-xpost.m4b [V. E. Schwab]", false ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2, V. E. Schwab] English M4B", false ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2, V. E. Schwab] English [MP3 320]", false ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2, V. E. Schwab] English M4B 64", false ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2, V. E. Schwab] English MP3 320 [Volume 8]", true ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia 8, V. E. Schwab] English M4B", true ]
    ].each do |release_title, expected_extra|
      narrator_result = SearchResult.new(title: release_title, seeders: 25)
      narrator_score = ReleaseScorer.score(narrator_result, caspian_audio_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(narrator_result, caspian_audio_request), release_title
      assert_equal !expected_extra, narrator_score.breakdown[:auto_select_allowed], "#{release_title} #{narrator_score.breakdown.inspect}"
    end

    dune_messiah = Book.create!(
      title: "Dune Messiah",
      author: "Frank Herbert",
      book_type: :audiobook,
      series: "Dune",
      series_position: "2"
    )
    dune_messiah_request = Request.create!(book: dune_messiah, user: @user, status: :pending, language: "en")
    dune_bitrate = SearchResult.new(title: "Frank Herbert - Dune Messiah [Dune 2] English MP3 320", seeders: 25)
    dune_bitrate_score = ReleaseScorer.score(dune_bitrate, dune_messiah_request)
    assert_equal false, ReleaseScorer.extra_title_words?(dune_bitrate, dune_messiah_request)
    assert dune_bitrate_score.breakdown[:auto_select_allowed]
  end

  test "rejects zero-padded sequel numbers exposed after metadata cleanup" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    ebook_request = Request.create!(book: ebook, user: @user, status: :pending, language: "en")

    [
      "J R R Tolkien - The Hobbit [Illustrated by Alan Lee] [0002] English EPUB",
      "J R R Tolkien - The Hobbit [Middle Earth 01] [0002] English EPUB-xpost.epub",
      "J R R Tolkien - The Hobbit [Illustrated by Alan Lee] (0002) English EPUB",
      "J R R Tolkien - The Hobbit [Illustrated by Alan Lee] [٠٠٠٢] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [1000] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [9999] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [retail] [0002] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [retail] [2] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [retail] [1000] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [retail] [9999] English EPUB",
      "J. R. R. Tolkien - The Hobbit 2nd Edition [retail] [0002] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 01] [retail] [0002] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Illustrated] [retail] [0002] English EPUB"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, ebook_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, ebook_request), release_title
      refute score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    [
      "J R R Tolkien - The Hobbit [Illustrated by Alan Lee] [2024] English EPUB",
      "J R R Tolkien - The Hobbit [Illustrated by Alan Lee] [1603] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Illustrated by Alan Lee] [retail] [2024] English EPUB"
    ].each do |release_title|
      year_release = SearchResult.new(title: release_title, seeders: 25)
      year_score = ReleaseScorer.score(year_release, ebook_request)
      assert_equal false, ReleaseScorer.extra_title_words?(year_release, ebook_request), release_title
      assert year_score.breakdown[:auto_select_allowed], "#{release_title} #{year_score.breakdown.inspect}"
    end
  end

  test "rejects compact bbc drama labels in series tags and scene groups" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    audiobook_request = Request.create!(book: audiobook, user: @user, status: :pending, language: "en")

    [
      "J R R Tolkien - The Hobbit [BBCDRAMA 01] English M4B",
      "J R R Tolkien - The Hobbit English M4B-BBCDRAMA-xpost.m4b",
      "J R R Tolkien - The Hobbit [BBCDrama 01] English M4B",
      "J R R Tolkien - The Hobbit English M4B-BBCDrama-xpost.m4b",
      "J R R Tolkien - The Hobbit [BBCDRAMACD 01] English M4B",
      "J R R Tolkien - The Hobbit English M4B-BBCDRAMACD-xpost.m4b"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, audiobook_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, audiobook_request), release_title
      refute score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    [
      "J R R Tolkien - The Hobbit English M4B-NODE-xpost.m4b",
      "J R R Tolkien - [Middle Earth 01] - The Hobbit English M4B"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25, provider_payload: { "series" => "Middle Earth" })
      score = ReleaseScorer.score(result, audiobook_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, audiobook_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "rejects unicode slash continuations before series and bare narrator tags" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    ebook_request = Request.create!(book: ebook, user: @user, status: :pending, language: "en")
    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    audiobook_request = Request.create!(book: audiobook, user: @user, status: :pending, language: "en")

    [
      [ ebook_request, "J R R Tolkien - The Hobbit \u2215 [Zombies 01] English EPUB" ],
      [ audiobook_request, "J R R Tolkien - The Hobbit \u2044 [Zombie Apocalypse] English M4B" ],
      [ audiobook_request, "J. R. R. Tolkien - The Hobbit\u2215 [Zombie Apocalypse] English M4B" ],
      [ audiobook_request, "J. R. R. Tolkien - The Hobbit/ [Zombie Apocalypse] English M4B" ],
      [ audiobook_request, "J. R. R. Tolkien - The Hobbit+ [Zombie Apocalypse] English M4B" ],
      [ ebook_request, "J. R. R. Tolkien - The Hobbit The Hobbit\u2215 [Zombies 01] English EPUB" ],
      [ ebook_request, "J. R. R. Tolkien - The Hobbit The Hobbit/ [Zombies 01] English EPUB" ],
      [ ebook_request, "J. R. R. Tolkien - The Hobbit The Hobbit+ [Zombies 01] English EPUB" ]
    ].each do |request, release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, request), release_title
      refute score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "handles terminal usenet suffix after trailing book extension with derivative veto" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    ebook_request = Request.create!(book: ebook, user: @user, status: :pending, language: "en")
    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Andy Serkis", book_type: :audiobook)
    audiobook_request = Request.create!(book: audiobook, user: @user, status: :pending, language: "en")

    [
      [ ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-NODE.epub-xpost", false ],
      [ ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub", false ],
      [ ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-NODE.epub-xpost [ae4f95443]", false ],
      [ audiobook_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE.m4b-xpost [Andy Serkis]", false ],
      [ ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-StudyGuide.epub-xpost", true ],
      [ ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-StudyGuide-xpost.epub", true ],
      [ ebook_request, "J. R. R. Tolkien - The Hobbit and EPUB-NODE.epub-xpost [Middle Earth 01]", true ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "keeps abridgment check isolated from titles ending in un" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    tous = Book.create!(title: "Tous pour un", author: "Jane Author", book_type: :audiobook)
    tous_request = Request.create!(book: tous, user: @user, status: :pending, language: "en")

    [
      [ "Jane Author - Tous pour un [A-bridged] [Illustrated by Alan Lee] English M4B", true ],
      [ "Jane Author - Tous pour un [A\u200Dbridged] [Illustrated by Alan Lee] English M4B", true ],
      [ "Jane Author - Tous pour un [Abridged] [Illustrated by Alan Lee] English M4B", true ],
      [ "Jane Author - Tous pour un [Narrated by Full Cast] [A-bridged] English M4B", true ],
      [ "Jane Author - Tous pour un [Un-abridged] [Illustrated by Alan Lee] English M4B", false ],
      [ "Jane Author - Tous pour un [Un\u200Dabridged] [Illustrated by Alan Lee] English M4B", false ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, tous_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, tous_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    american_gods = Book.create!(title: "American Gods", author: "Neil Gaiman", book_type: :audiobook)
    american_gods_request = Request.create!(book: american_gods, user: @user, status: :pending, language: "en")
    [
      "Neil Gaiman - American Gods [Narrated by Full Cast] Unabridged Retail 1 English M4B",
      "Neil Gaiman - American Gods [Narrated by Full Cast] [Un-abridged] English M4B",
      "Neil Gaiman - American Gods [Narrated by Full Cast] [Un\u200Dabridged] English M4B"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, american_gods_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, american_gods_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    hobbit_audio = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Andy Serkis", book_type: :audiobook)
    hobbit_audio_request = Request.create!(book: hobbit_audio, user: @user, status: :pending, language: "en")
    [
      "J R R Tolkien - The Hobbit [Un-abridged] [Andy Serkis] English M4B",
      "J R R Tolkien - The Hobbit [Un\u200Dabridged] [Andy Serkis] English M4B",
      "J R R Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Un-abridged] [Andy Serkis]"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, hobbit_audio_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, hobbit_audio_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "enforces exposed number checks when recorded series has no position while preserving legacy retail releases" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    caspian = Book.create!(
      title: "Prince Caspian",
      author: "C. S. Lewis",
      book_type: :ebook,
      series: "Chronicles of Narnia",
      series_position: nil
    )
    caspian_request = Request.create!(book: caspian, user: @user, status: :pending, language: "en")

    [
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [Illustrated by Alan Lee] [retail] [Volume 8] English EPUB", true ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [Illustrated by Alan Lee] [retail] [0002] English EPUB", true ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [Illustrated by Alan Lee] [Volume 8] English EPUB", true ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia 8] [Chronicles of Narnia] [Illustrated by Alan Lee] [Volume 8] English EPUB", true ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [C. S. Lewis] [Volume 8] [Illustrated by Alan Lee] English EPUB", true ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia 8] [Chronicles of Narnia] [C. S. Lewis] [Volume 8] [Illustrated by Alan Lee] English EPUB", true ],
      [ "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia 8] [Chronicles of Narnia 9]", true ],
      [ "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia 2003] [Chronicles of Narnia 2024]", true ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [Volume 8] [Chronicles of Narnia] [Volume 9] [Illustrated by Alan Lee] English EPUB", true ],
      [ "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia 8] [Chronicles of Narnia 08]", false ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia 8] [Chronicles of Narnia 08] [Illustrated by Alan Lee] English EPUB", false ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [Illustrated by Alan Lee] English EPUB", false ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2] [Illustrated by Alan Lee] English EPUB", false ],
      [ "C. S. Lewis - Prince Caspian [Chronicles of Narnia] [Volume 2] [Illustrated by Alan Lee] English EPUB", false ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, caspian_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, caspian_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    dune = Book.create!(title: "Dune", author: "Frank Herbert", book_type: :ebook)
    dune_request = Request.create!(book: dune, user: @user, status: :pending, language: "en")
    [
      "Frank Herbert - Dune Retail 1 English EPUB",
      "Frank Herbert - Dune Retail 1 English EPUB-NODE",
      "Frank Herbert - Dune Retail 1 English EPUB-NODE.zip",
      "Frank Herbert - Dune Retail 1 English EPUB.epub"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, dune_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, dune_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "accepts valid isbns and bare audio bitrates in wrapper trailers while rejecting conflicts" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    caspian_ebook = Book.create!(
      title: "Prince Caspian",
      author: "C. S. Lewis",
      book_type: :ebook,
      series: "Chronicles of Narnia",
      series_position: "2"
    )
    caspian_ebook_request = Request.create!(book: caspian_ebook, user: @user, status: :pending, language: "en")
    caspian_audio = Book.create!(
      title: "Prince Caspian",
      author: "C. S. Lewis",
      book_type: :audiobook,
      series: "Chronicles of Narnia",
      series_position: "2"
    )
    caspian_audio_request = Request.create!(book: caspian_audio, user: @user, status: :pending, language: "en")

    [
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia 2] [9780141182803]", false ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia 2] [0064471055]", false ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [9780141182803]", false ],
      [ caspian_audio_request, "C. S. Lewis - Prince Caspian English MP3-NODE-xpost.mp3 [Chronicles of Narnia 2] [MP3 320]", false ],
      [ caspian_audio_request, "C. S. Lewis - Prince Caspian English MP3-NODE-xpost.mp3 [Chronicles of Narnia 2] [320 MP3]", false ],
      [ caspian_audio_request, "C. S. Lewis - Prince Caspian English MP3-NODE-xpost.mp3 [MP3 320]", false ],
      [ caspian_audio_request, "C. S. Lewis - Prince Caspian English MP3-NODE-xpost.mp3 [Chronicles of Narnia 2] [Volume 8]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia 2] [0000000008]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [0000000008]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Volume] [2024]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Volume,] [2024]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Volume;] [2024]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian [Chronicles of Narnia Volume] [2024] English EPUB", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian [Chronicles of Narnia Volume], [2024] English EPUB", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian [Chronicles of Narnia Volume]; [2024] English EPUB", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Volume] [3 Files] [2024]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Volume] [3 Files]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian [Chronicles of Narnia Volume] [3 Files] English EPUB", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Volume 2] [3 Files] [2024]", false ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Volume 2] [3 Files]", false ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia Volume 2] [2024]", false ],
      [ caspian_audio_request, "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2] [2 CDs] (2024) English M4B", false ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-NODE-xpost.epub [Chronicles of Narnia 2] [2024]", false ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia 2024]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2024] English EPUB", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles.of.Narnia.2024]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian [Chronicles.of.Narnia.2024] English EPUB", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian [Chronicles.of.Narnia.2] [Chronicles.of.Narnia.2024] English EPUB", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles.of.Narnia.2.5]", true ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles of Narnia 2] [2021]", false ],
      [ caspian_ebook_request, "C. S. Lewis - Prince Caspian [Chronicles of Narnia 2] [2021] English EPUB", false ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    caspian_decimal = Book.create!(
      title: "Prince Caspian",
      author: "C. S. Lewis",
      book_type: :ebook,
      series: "Chronicles of Narnia",
      series_position: "2.5"
    )
    caspian_decimal_request = Request.create!(book: caspian_decimal, user: @user, status: :pending, language: "en")
    decimal_dotted = SearchResult.new(
      title: "C. S. Lewis - Prince Caspian English EPUB-xpost.epub [Chronicles.of.Narnia.2.5]",
      seeders: 25
    )
    decimal_dotted_score = ReleaseScorer.score(decimal_dotted, caspian_decimal_request)
    assert_equal false, ReleaseScorer.extra_title_words?(decimal_dotted, caspian_decimal_request)
    assert decimal_dotted_score.breakdown[:auto_select_allowed]

    hobbit = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    hobbit_request = Request.create!(book: hobbit, user: @user, status: :pending, language: "en")
    [
      [ "J R R Tolkien - The Hobbit English EPUB-CHAPTERS-xpost.epub (retail)", true ],
      [ "J R R Tolkien - The Hobbit English EPUB-CHAPTERS [ae4f95443] (retail)", true ],
      [ "J R R Tolkien - The Hobbit English EPUB-CHAPTERS-xpost.epub", true ],
      [ "J R R Tolkien - The Hobbit English EPUB-CHAPTERS [Middle Earth 01]", true ],
      [ "J R R Tolkien - The Hobbit English EPUB-CHAPTERS (Illustrated by Alan Lee)", true ],
      [ "J R R Tolkien - The Hobbit English EPUB-CHAPTERSONLY-xpost.epub (retail)", true ],
      [ "J R R Tolkien - The Hobbit English EPUB-ChaptersOnly-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PartTwo-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PARTTWO-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-BOOKII-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-VOLUMEII-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-BookI-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-BookI.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PartXVI-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PartXVI [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-VolumenIV-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-VolumenIV.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-VolumenIV [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-VolumeNine-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERSXVI.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERSXVI-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERSXVI [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-ChapterSeven-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PartieXVI [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PartieXVI-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PARTEXVI-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PARTEXVI [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PartEight-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PartEleven-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PART4OF6-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PART4OF6V2-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PART4OF6VBR-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PARTIITOIV-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PARTTWOTOFOUR-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PARTTWOTHROUGHFIVE-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PARTTWOOFTHREE-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PARTTWENTYONE [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PARTTWENTYONE-xpost.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Middle Earth PartTwentyOne 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Middle Earth Part Twenty One 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth PartTwenty-One 01] English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Middle Earth PartTwenty-One 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Middle Earth PartTwenty’One 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth PartTwenty’One 01] English EPUB-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-ABRFB2.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-ABRCBZ.epub (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS.(retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE.(retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS.[ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE.[ae4f95443].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS.epub.[English].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE.epub.[English].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS_[ae4f95443]_.zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE_[ae4f95443]_.zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS-[ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-[ae4f95443].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS / [retail] / [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS English [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS ! [retail] ! [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English [EPUB-CHAPTERS] [ae4f95443].zip", true ],
      [ "[EPUB-CHAPTERS] J. R. R. Tolkien - The Hobbit English EPUB [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-BANDEN1OF2-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOS1OF2-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-STUKKEN1OF2-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOS1DE2-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-BANDEN1VAN2-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-STUKKEN1VAN2-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-TEILE1VON2-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOS1Y2-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOS1Y2.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOS1Y2 [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOS1HASTAII-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOS1HASTAII.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOS1HASTAII [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOSIHASTAII-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOSIYII-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CAPITULOSIYII [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-FILED-xpost.epub", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-BANDERSNATCH-xpost.epub", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-BOOKMEND-xpost.epub", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB–CHAPTERS-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB.CHAPTERS-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit (Illustrated by Jane Doe and An Unexpected-Journey) English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit (Illustrated by Jane Doe and A New’Adventure) English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit (Illustrated by An Nguyen) English EPUB", false ],
      [ "J. R. R. Tolkien - The Hobbit (Illustrated by A O'Brien) English EPUB", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE [ae4f95443] EN", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE [ae4f95443] EN.zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub EN.zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub DL", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub MULTI", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub AZW3", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE [ae4f95443].zip AZW3", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE AZW3", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE (٢٠٢٤)", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE [A1B2C3D4] [English]", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE [AABBCCDD] [English]", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE [12345678]", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE [CD000002]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE [00000001]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS [AABBCCDD] [English]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Appendix 01] English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit [Appendices 01] English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Appendix 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-APPENDIX-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit [Interlude 01] English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit [Table of Contents 01] English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Table of Contents 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-REVISED-CHAPTERS-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-EDITION-CHAPTERS-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit [Season 01] English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Season 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-SEASON01-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub.EN.", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub English", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-ZOMBIES-xpost.epub English", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-DELUXE [ae4f95443] EN", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-SAGA-xpost.epub English", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE English", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS-xpost.epub English", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Middle Earth Bücher 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Middle Earth Banden 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Middle Earth Delen 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Middle Earth Томы 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Middle Earth Part 1]", true ],
      [ "J. R. R. Tolkien - [Discworld 01] - The Hobbit English EPUB-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit (Illustrated by Antonín Dvořák) English EPUB", false ],
      [ "J. R. R. Tolkien - [Dvořák Cycle 01] - The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien - [Dvořákof 01] - The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE.epub [English].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS.epub [English].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE.epub (retail)-xpost", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS.epub (retail)-xpost", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE.epub \" [ ae4f95443 ] \".zip (retail)", false ],
      [ "J. R. R. Tolkien - [Twenty Thousand Leagues 01] - The Hobbit English EPUB-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [ae4f95443].zip (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub-xpost (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [ae4f95443]-xpost.zip (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE.epub-xpost.epub-xpost.epub-xpost.epub-xpost (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS.epub-xpost.epub-xpost.epub-xpost.epub-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS-xpost.epub [ae4f95443].zip (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [ae4f95443].zip [Zombies]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Part XVI 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Vol II 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB [ae4f95443] [Part Two 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Part Eleven 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [T II 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [PartXVI 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [XVI 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Middle Earth Part XVI 01]", true ],
      [ "J. R. R. Tolkien - [Middle Earth 01] - The Hobbit English EPUB-xpost.epub", true ],
      [ "J. R. R. Tolkien - [Middle Earth 01] - The Hobbit English EPUB [ae4f95443]", true ],
      [ "J. R. R. Tolkien - [Band of Brothers 01] - The Hobbit English EPUB-xpost.epub", true ],
      [ "J. R. R. Tolkien - [World War II 01] - The Hobbit English EPUB-xpost.epub", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-BookMix-xpost.epub (retail)", false ],
      [ "J R R Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Collected Novels]", true ],
      [ "J R R Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Collected Works]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Collected 2021 Novels]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [Complete 2021 Novels]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB [Collected 2021 Novels]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB [Complete 2021 Novels]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Complete Illustrated Novels]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB [Complete Illustrated Novels]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Collected English Novels]", true ],
      [ "J R R Tolkien - The Hobbit English EPUB [ae4f95443] [Collected Novels]", true ],
      [ "J R R Tolkien - The Hobbit English EPUB [ae4f95443] [Complete Novels]", true ],
      [ "J R R Tolkien - The Hobbit [Middle Earth 01] [Collected Novels] English EPUB", true ],
      [ "J R R Tolkien - The Hobbit English EPUB-CHAPTERS [ae4f95443] [Collected Novels]", true ],
      [ "J R R Tolkien - The Hobbit English EPUB-NODE-xpost.epub (A Novel)", false ],
      [ "J R R Tolkien - The Hobbit English EPUB-NODE-xpost.epub (A Novel) [2021]", false ],
      [ "J R R Tolkien - The Hobbit English EPUB [ae4f95443] (A Novel)", false ],
      [ "J. R. R. Tolkien - [01–03] The Hobbit English EPUB-NODE-xpost.epub", true ],
      [ "J. R. R. Tolkien - [01]–[03] The Hobbit English EPUB-NODE-xpost.epub", true ],
      [ "J. R. R. Tolkien - [01–03 & 05–08] The Hobbit English EPUB-NODE-xpost.epub", true ],
      [ "J. R. R. Tolkien - [01–03 files] The Hobbit English EPUB-NODE-xpost.epub", true ],
      [ "J. R. R. Tolkien - [01, 03 files] The Hobbit English EPUB-NODE-xpost.epub", true ],
      [ "J. R. R. Tolkien - [01], [03 files] The Hobbit English EPUB-NODE-xpost.epub", true ],
      [ "J. R. R. Tolkien - [01.03.files] The Hobbit English EPUB-NODE-xpost.epub", true ],
      [ "J. R. R. Tolkien - [01 & 03 files] The Hobbit English EPUB-NODE-xpost.epub", true ],
      [ "J. R. R. Tolkien - [2024 - 3 files] The Hobbit English EPUB-NODE-xpost.epub", false ],
      [ "J. R. R. Tolkien - [3 files] The Hobbit English EPUB-NODE-xpost.epub", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB [Middle Earth 01] [Middle Earth 02]", true ],
      [ "J. R. R. Tolkien - [Middle Earth 01] [Middle Earth 02] The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien - [Middle Earth 01] [Middle Earth 1] The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien - [2024] The Hobbit English EPUB-NODE-xpost.epub", false ],
      [ "J. R. R. Tolkien - (2024-05-12) The Hobbit English EPUB-NODE-xpost.epub", false ],
      [ "J. R. R. Tolkien - (978-0-14-118280-3) The Hobbit English EPUB-NODE-xpost.epub", false ],
      [ "J. R. R. Tolkien - (0-8044-2957-X) The Hobbit English EPUB-NODE-xpost.epub", false ],
      [ "J. R. R. Tolkien - (0-8044-2957-x) The Hobbit English EPUB-NODE-xpost.epub", false ],
      [ "J. R. R. Tolkien - (080442957X) The Hobbit English EPUB-NODE-xpost.epub", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub (0-8044-2957-X)", false ],
      [ "J. R. R. Tolkien - (0-8044-2957-9) The Hobbit English EPUB-NODE-xpost.epub", true ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, hobbit_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, hobbit_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    complete_novels = Book.create!(title: "The Complete Novels", author: "Jane Austen", book_type: :ebook)
    complete_novels_request = Request.create!(book: complete_novels, user: @user, status: :pending, language: "en")
    complete_novels_result = SearchResult.new(title: "Jane Austen - The Complete Novels English EPUB-xpost.epub", seeders: 25)
    complete_novels_score = ReleaseScorer.score(complete_novels_result, complete_novels_request)
    assert_equal false, ReleaseScorer.extra_title_words?(complete_novels_result, complete_novels_request)
    assert complete_novels_score.breakdown[:auto_select_allowed]

    hobbit_audio = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Andy Serkis", book_type: :audiobook)
    hobbit_audio_request = Request.create!(book: hobbit_audio, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGED-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGED.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGED-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGED [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGED2024-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGEDV2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGEDV2.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGEDV2-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGEDV2 [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDVBR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDVBR.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDVBR-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDVBR [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDMP3-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDMP3.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDMP3-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDMP3 [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDMP3V2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDMP3V2.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDMP3V2-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDMP3V2 [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRV2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRV2.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRV2-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRV2 [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRVBR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRFB2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRDISC-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRDISCS-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CDABR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CDSABR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISCABR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CDFLACABR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CDWAVABR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-RETAILFLACABR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CDFLAC-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CD-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CD1OF2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC1OF2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLACDISC1OF2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-RETAILDISC1OF2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP3PART1OF2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CDPART1OF2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP364KDISC1OF2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP364KDISC1OF2.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP364KDISC1OF2 [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP364KABR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CDFLACMP3WAVRETAILDISC1OF2.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP364K-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLACSTEREOABR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-HQMP364KABR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP3MONODISC1OF2-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLACMONOABR [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-RETAILSTEREOABR.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLACSTEREO-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-HQMP364K-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP3UNABRDISC1OF2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP3UNABRIDGEDDISC1OF2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP3UNABRDISC1OF2.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP3UNABRDISC1OF2 [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLACLOSSLESSABR-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLAC24BITABR-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLAC44100HZDISC1OF2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLAC24BIT48000HZDISC1OF2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLAC44100HZDISC1OF2.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLAC44100HZDISC1OF2 [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLAC44100HZ-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLAC44K1DISC1OF2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLAC44K1HZDISC1OF2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLAC44K1-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC1AND2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CD1AND2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP3UNABR-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FLACLOSSLESS-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and A New Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and A New-Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and A New.Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b (Read by Jim Dale and A New-Adventure)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Jim Dale and A New Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by Antonín Dvořák] English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Antonín Dvořák] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CD1OF2.zip (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC1OF2 [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISCTWOOFTHREE-xpost.m4b (retail)", true ],
      [ "[Middle Earth Disc 1] J. R. R. Tolkien - The Hobbit English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth Disc 1] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Disc 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth CD 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Disk 1]", true ],
      [ "[Middle Earth Parts 1] J. R. R. Tolkien - The Hobbit English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Parts 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Tomes 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Vols 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Bücher 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Bände 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Banden 1]", true ],
      [ "[Middle Earth Bandersnatch 1] J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Teile 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Delen 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Boeken 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Томы 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Части 1]", true ],
      [ "[Middle Earth Bücher 1] J. R. R. Tolkien - The Hobbit English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS English [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE English [ae4f95443].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS ! [retail] ! [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English [M4B-CHAPTERS] [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English [M4B-MP3-CHAPTERS] [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-MP3-CHAPTERS English [ae4f95443].zip", true ],
      [ "[M4B-CHAPTERS] J. R. R. Tolkien - The Hobbit English M4B [ae4f95443].zip", true ],
      [ "(M4B-CHAPTERS) J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English (M4B-CHAPTERS) [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English [M4B-NODE] [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS-[ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-[ae4f95443].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS-[ae4f95443]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-[ae4f95443]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS—[ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS / [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE / [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS / [retail] / [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE / [retail] / [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS : [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS , [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS ; [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS | [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [1 CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART1OF224KBPS-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART1OF224K-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART1OF128K-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART1OF128KBPS-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART1OF224KBPS.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART1OF224KBPS [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGED.m4b.[English].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS.m4b “[ae4f95443]”.zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE.m4b “[ae4f95443]”.zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART4OF664K-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART4OF664KBPS-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART4OF664K.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART4OF664K-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART4OF664K [ae4f95443] (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PART4OF256K-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGED.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGED.m4b (retail).m4b.zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGED.zip (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGED.m4b.zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-ABR.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE.m4b [English].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS.m4b [English].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE.m4b (retail)-xpost", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS.m4b-xpost.m4b-xpost.m4b-xpost.m4b-xpost (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE.m4b-xpost.m4b-xpost.m4b-xpost.m4b-xpost (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Abridged]", false ],
      [ "J. R. R. Tolkien - The Hobbit [Abridged] English M4B-NODE.zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-UNABRV2-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-UNABRIDGEDMP3-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGEDVBR-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOABRIDGED64K-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-M4BABRIDGED-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-M4BABRIDGED2024-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOCHAPTERS-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOSAMPLE-xpost.m4b (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Andy Serkis Part II]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443] [Narrated by Andy Serkis Abbreviated]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by Andy Serkis Part II] English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by Andy Serkis Abbreviated] English M4B-NODE [ae4f95443]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Andy Serkis PartTwentyOne]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Andy Serkis PartTwenty-One]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by Andy Serkis PartTwenty-One] English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Andy Serkis PartTwo-Of-Three]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by Andy Serkis PartTwo-Of-Three] English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Andy Serkis PartTwenty.One]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by Andy Serkis PartTwenty.One] English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Part Two]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Andy Serkis]", false ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by Andy Serkis] English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443] [Narrated by Andy Serkis]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [ae4f95443].zip (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [ae4f95443].zip [Andy Serkis]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOUNABRIDGEDV2-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-UNABRIDGEDVBR-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODEV2-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOUNABRIDGED-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOUNABRIDGED.m4b (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOUNABRIDGED-xpost (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIOUNABRIDGED [ae4f95443] (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-UNABRIDGEDAUDIO-xpost.m4b (retail)", false ],
      [ "J. R. R. Tolkien - [Disc 1 of 2] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [CD 1/2] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [01 of 03] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Disc 1 of 2] The Hobbit English M4B-NODE [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - [CD 1/2] The Hobbit English M4B-NODE [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - [01 of 03] The Hobbit English M4B-NODE [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - [Disc 1] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Disc–1] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Disc—1] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Disc\u20111] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Disc–1] The Hobbit English M4B-NODE [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - [Part 1] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Part–1] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Discs 1] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Disc/1] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Part 1] The Hobbit English M4B-NODE [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - [Disc/1] The Hobbit English M4B-NODE [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - [Part Two] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Part Two] The Hobbit English M4B-NODE [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - [Book 1] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Vol 1] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Part XVI] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Part 0001] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [Part 1 CD] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Disc 2024 of 2025]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443].zip [Disc 2024 of 2025]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Disc 64 M4B]", true ],
      [ "J. R. R. Tolkien - The Hobbit [CD0002] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [CD0002]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443]", false ],
      [ "J. R. R. Tolkien - The Hobbit [Clip 01] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Ep 01] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Ep 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-EP01-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-S01E01-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-S02-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-E02-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit [Side 2] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Side 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Side B] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-SIDE2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-SIDEB-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-SIDEE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISCB-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISCO-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Disc A]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC-A-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PARTG-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PARTY-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [Disc] [2024]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [Disc] [1 File]", false ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [Disc] [1 File 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [Disc] [1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Pt 1 File]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Pt. 1 File]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Pt 2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [Chapters 2024]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [Chapters] (2024)", false ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [Chapters] [1 File]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [3 Files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [10 Hours]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [10:12:34]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [10:12]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters]_10:12:34", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters]_10:12", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] 10:12", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters]_10", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [10.5 Hours]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [1/1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [1 of 1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [١/١]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters 1 of 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [1 of 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [١/٢]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters] [2/3]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters 2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B - [CD] (2024 Revised Edition)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B - [CD] (2024 Edition)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] (2024 Reprint)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] (2024 Reprint 128kbps)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B CD (2024 Reprint 128kbps)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B CD (2024 Reprint 10 Hours)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] (2024 Reprint 10 Hours)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] (2024 Reprint 10:12)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] (2024 Reprint 10.5 Hours)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] 10:12", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] [10:12:34]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] [2024]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD 2024 Reprint]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] [10:12]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] 10:12", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] 10:12:34", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] 10", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] [10:12–10:35]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] [10:12:00–10:35:00]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] 10:12 - 10:35", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] [10:12] - [10:35]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] [10:12]--[10:35]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Chapters] 10:12_-_10:35", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] [2024 10:12_-_10:35]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] [2024 10:12_to_10:35]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] [2024 10:12 → 10:35]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] [2024 10:12 | 10:35]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] [2024 10:12 – to – 10:35]", true ],
      [ "J. R. R. Tolkien - [10:12–10:35] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [CD] [2024 10:12] – [10:35] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [CD] [2024 10:12] The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - [01–03] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [01]–[03] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [01–03 & 05–08] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [01–03 files] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [01, 03 files] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [01], [03 files] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [01.03.files] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [01 & 03 files] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [2024 - 3 files] The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - [3 files] The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth 01] [Middle Earth 02]", true ],
      [ "J. R. R. Tolkien - [Middle Earth 01] [Middle Earth 02] The Hobbit English M4B", true ],
      [ "J. R. R. Tolkien - [Middle Earth 01] [Middle Earth 1] - The Hobbit English M4B", true ],
      [ "J. R. R. Tolkien - (0-8044-2957-X) The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - (0-8044-2957-x) The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - (080442957X) The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b (0-8044-2957-X)", false ],
      [ "J. R. R. Tolkien - (0-8044-2957-9) The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [01/03] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [2024] The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] (2024 Reprint 128kbps)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] (2024 Reprint 10:12)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] (2024 10:12)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] (2024 Reprint 2 Files)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] [2024]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Disc] [2024]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] (2024, Revised Edition,)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc] [2024,]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 2024 Revised Edition]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Reenactment 1] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-REENACTMENT-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Completely Rewritten]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Pastiche 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-PASTICHE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [Single File] (2024)", false ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [Multi-File] (2024)", false ],
      [ "J. R. R. Tolkien - The Hobbit [Andy Serkis] English M4B [2 CDs] (2024)", false ],
      [ "J. R. R. Tolkien - The Hobbit (Narrated by J E Freeman) English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit (Narrated by J E Freeman and Andy Serkis) English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit (Narrated by J E Freeman Reimagined) English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CLIP-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B 2 CDs 2024", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B 2 CDs 3 files", false ],
      [ "J. R. R. Tolkien - The Hobbit [Disc 2 Files] English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Disc 1 File]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Disc One File]", true ],
      [ "J. R. R. Tolkien - [Disc 1 File] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [1 File]", false ],
      [ "J. R. R. Tolkien - The Hobbit [Disc ......................... 2 Files] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Disc ———————— 2 Files] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B 2 CDs Disc 2", true ],
      [ "J. R. R. Tolkien - The Hobbit [Chapters] (١٢٨ kbps) English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Unexpected Journey] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Unexpected Journey] English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [File 1 of 2] The Hobbit English M4B-NODE-xpost.m4b", true ],
      [ "J. R. R. Tolkien - [2 CDs] The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - [1 CD] The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - [2 Discs] The Hobbit English M4B-NODE-xpost.m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B–CHAPTERS-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B—CHAPTERS-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B\u2011CHAPTERS-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B.CHAPTERS-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B_CHAPTERS-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B–CHAPTERS [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B.CHAPTERS [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIO-CHAPTERS-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-AUDIO-CHAPTERS [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B/CHAPTERS-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B/CHAPTERS [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-128-KBPS-CHAPTERS-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-128.KBPS-CHAPTERS [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC1ANDIIAND3-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC1ANDIIAND3.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC1ANDIIAND3 [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISCIAND2ANDIII-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FILE1OF2-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FILE1OF2.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-FILE1OF2 [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-TRACK1OF12-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC1AND2AND3-xpost.m4b", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-DISC1AND2AND3 [ae4f95443].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and An Unexpected.Journey]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and An Unexpected-Journey]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443].zip (Read by Jim Dale and An Unexpected-Journey)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and A New’Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and A New'Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by An Unexpected-Journey]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443].zip [Narrated by An Unexpected-Journey]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and A.New.Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443].zip [Narrated by Jim Dale and A.New.Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443].zip [Narrated by Jim Dale and A.New Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by An.Unexpected Journey]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and An.Unexpected Journey]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Narrated by Jim Dale and A’New Adventure]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443].zip [Narrated by An’Unexpected Journey]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by Andy Serkis Unabr.] English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by An Nguyen Unabr.] English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by Jim Dale and Andy Serkis Unabr.] English M4B", false ],
      [ "[1/3] - \"J. R. R. Tolkien - The Hobbit English M4B\" (retail)", false ],
      [ "[1/3] - “J. R. R. Tolkien - The Hobbit English M4B” (retail)", false ],
      [ "[1/3] - \"J. R. R. Tolkien - The Hobbit\" English M4B", false ],
      [ "[1/3] - “J. R. R. Tolkien - The Hobbit” English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Narrated by An Nguyen Unabridged] English M4B", false ],
      [ "[1/3] - ‘J. R. R. Tolkien - The Hobbit [Narrated by A O’Brien] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b 128kbps", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443] 128kbps", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b 128kbps.zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b TRI-AUDIO", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b QUAD AUDIO", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b QUAD.AUDIO", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b Multi-File", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b DUAL AUDIO", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b AUDIO", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443].zip DUAL AUDIO", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443].zip AUDIO", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [ae4f95443].zip M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE M4B [ae4f95443].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE DUAL AUDIO", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE AUDIO", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE AUDIO [ae4f95443].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE 128kbps", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE 128kbps [ae4f95443].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE TRI-AUDIO", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE QUAD AUDIO", true ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, hobbit_audio_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, hobbit_audio_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    jim_dale_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Jim Dale", book_type: :audiobook)
    jim_dale_request = Request.create!(book: jim_dale_book, user: @user, status: :pending, language: "en")
    [
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Cher and Jim Dale]",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Jim Dale and Cher]",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Björk and Jim Dale]",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by M.I.A. and Jim Dale]",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Jim Dale and will.i.am]",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Anthony Read and Jim Dale]",
      "J. R. R. Tolkien - The Hobbit English M4B (Read by Anthony Read and Jim Dale)",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Cher and Jim Dale and Björk]",
      "J. R. R. Tolkien - The Hobbit English M4B (Read by Cher and Jim Dale and Björk)",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by A. A. Milne and Jim Dale]",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by A. Smith-Jones and Jim Dale]",
      "J. R. R. Tolkien - The Hobbit [Narrated by Jim Dale and An Nguyen Unabridged] English M4B",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Jim Dale and An Nguyen]",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Jim Dale and A O'Brien]",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Jim Dale and A. Smith-Jones]",
      "J. R. R. Tolkien - The Hobbit English M4B [Narrated by Jim Dale and A. A. Milne]"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, jim_dale_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, jim_dale_request), release_title
      assert score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    retail_book = Book.create!(title: "The Future of Retail", author: "Alex Smith", book_type: :audiobook)
    retail_request = Request.create!(book: retail_book, user: @user, status: :pending, language: "en")
    retail_chapters = SearchResult.new(
      title: "Alex Smith - The Future of Retail M4B-CHAPTERS English [ae4f95443].zip",
      seeders: 25
    )
    retail_chapters_score = ReleaseScorer.score(retail_chapters, retail_request)
    assert_equal true, ReleaseScorer.extra_title_words?(retail_chapters, retail_request)
    assert_equal false, retail_chapters_score.breakdown[:auto_select_allowed]

    retail_hyphen_chapters = SearchResult.new(
      title: "Alex Smith - The Future of Retail-M4B-CHAPTERS English [ae4f95443].zip",
      seeders: 25
    )
    retail_hyphen_chapters_score = ReleaseScorer.score(retail_hyphen_chapters, retail_request)
    assert_equal true, ReleaseScorer.extra_title_words?(retail_hyphen_chapters, retail_request)
    assert_equal false, retail_hyphen_chapters_score.breakdown[:auto_select_allowed]

    [
      "Alex Smith - The Future of Retail-CHAPTERS English M4B [ae4f95443].zip",
      "Alex Smith - The Future of Retail-CHAPTERS English M4B-xpost.m4b",
      "Alex Smith - The Future of Retail–CHAPTERS English M4B-xpost.m4b",
      "Alex Smith - The Future of Retail—CHAPTERS English M4B-xpost.m4b",
      "Alex Smith - The Future of Retail.CHAPTERS English M4B [ae4f95443].zip"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, retail_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, retail_request), release_title
      assert_equal false, score.breakdown[:auto_select_allowed], release_title
    end

    retail_chapters_book = Book.create!(title: "The Future of Retail-Chapters", author: "Alex Smith", book_type: :audiobook)
    retail_chapters_request = Request.create!(book: retail_chapters_book, user: @user, status: :pending, language: "en")
    protected_retail_chapters = SearchResult.new(
      title: "Alex Smith - The Future of Retail-Chapters English M4B",
      seeders: 25
    )
    protected_retail_chapters_score = ReleaseScorer.score(protected_retail_chapters, retail_chapters_request)
    assert_equal false, ReleaseScorer.extra_title_words?(protected_retail_chapters, retail_chapters_request)
    assert_equal true, protected_retail_chapters_score.breakdown[:auto_select_allowed]

    fraction_book = Book.create!(title: "9 1/2 Weeks", author: "Elizabeth McNeill", book_type: :audiobook)
    fraction_request = Request.create!(book: fraction_book, user: @user, status: :pending, language: "en")
    fraction_result = SearchResult.new(
      title: "Elizabeth McNeill - 9 1/2 Weeks English M4B-NODE-xpost.m4b",
      seeders: 25
    )
    fraction_score = ReleaseScorer.score(fraction_result, fraction_request)
    assert_equal false, ReleaseScorer.extra_title_words?(fraction_result, fraction_request)
    assert_equal true, fraction_score.breakdown[:auto_select_allowed]

    curly_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Andy Serkis", book_type: :audiobook)
    curly_request = Request.create!(book: curly_book, user: @user, status: :pending, language: "en")
    curly_result = SearchResult.new(
      title: "[1/3] - “J. R. R. Tolkien - The Hobbit (1937) English [Andy Serkis] [Chaptered].mp3”",
      seeders: 25
    )
    curly_score = ReleaseScorer.score(curly_result, curly_request)
    assert_equal false, ReleaseScorer.extra_title_words?(curly_result, curly_request)
    assert_equal true, curly_score.breakdown[:auto_select_allowed]

    worlds_book = Book.create!(title: "The War of the Worlds", author: "H. G. Wells", narrator: "Simon Vance", book_type: :audiobook)
    worlds_request = Request.create!(book: worlds_book, user: @user, status: :pending, language: "en")
    [
      [ "[1/3] - ‘H. G. Wells - The War of the Worlds’ English M4B", false ],
      [ "[1/3] - 'H. G. Wells - The War of the Worlds' English M4B", false ],
      [ "[1/3] - ‘H. G. Wells - The War of the Worlds’ [Narrated by Simon Vance] English M4B", false ],
      [ "[1/3] - ‘H. G. Wells - The War of the Worlds’ English M4B-NODE", false ],
      [ "[1/3] - ‘H. G. Wells - The War of the Worlds’ English M4B-NODE-xpost.m4b", false ],
      [ "[1/3] - ‘H. G. Wells - The War of the Worlds’ [Simon Vance] English M4B", false ],
      [ "[1/3] - ‘H. G. Wells - The War of the Worlds’ [Unexpected Journey] English M4B", true ],
      [ "[1/3] - ‘H. G. Wells - Smiths’ Choir The War of the Worlds English M4B", true ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, worlds_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, worlds_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    spanish_book = Book.create!(title: "El hobbit", author: "J. R. R. Tolkien", series: "El Señor de los Anillos", book_type: :ebook)
    spanish_request = Request.create!(book: spanish_book, user: @user, status: :pending, language: "es")
    [
      [ "J. R. R. Tolkien - El hobbit [Prólogo 01] Spanish EPUB", true ],
      [ "J. R. R. Tolkien - El hobbit Spanish EPUB-NODE-xpost.epub [Prólogo 01]", true ],
      [ "J. R. R. Tolkien - El hobbit [Muestra 01] Spanish EPUB", true ],
      [ "J. R. R. Tolkien - El hobbit Spanish EPUB-NODE-xpost.epub [Muestra 01]", true ],
      [ "J. R. R. Tolkien - El hobbit [Edición Abreviada 01] Spanish EPUB", true ],
      [ "J. R. R. Tolkien - [El Señor de los Anillos 01] - El hobbit Spanish EPUB", false ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, spanish_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, spanish_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    german_book = Book.create!(title: "Der Hobbit", author: "J. R. R. Tolkien", series: "Der Herr der Ringe", book_type: :ebook)
    german_request = Request.create!(book: german_book, user: @user, status: :pending, language: "de")
    [
      [ "J. R. R. Tolkien - Der Hobbit [Kapitel 01] German EPUB", true ],
      [ "J. R. R. Tolkien - Der Hobbit German EPUB-NODE-xpost.epub [Kapitel 01]", true ],
      [ "J. R. R. Tolkien - [Der Herr der Ringe 01] - Der Hobbit German EPUB", false ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, german_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, german_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    german_audio_book = Book.create!(title: "Der Hobbit", author: "J. R. R. Tolkien", narrator: "Gert Heidenreich", book_type: :audiobook)
    german_audio_request = Request.create!(book: german_audio_book, user: @user, status: :pending, language: "de")
    [
      [ "J. R. R. Tolkien - Der Hobbit [Gekürzte Lesung] German M4B", true ],
      [ "J. R. R. Tolkien - Der Hobbit [Folge 01] German M4B", true ],
      [ "J. R. R. Tolkien - Der Hobbit German M4B-NODE-xpost.m4b [Folge 01]", true ],
      [ "J. R. R. Tolkien - Der Hobbit (Narrated by Gert Heidenreich und Rufus Beck) German M4B", false ],
      [ "J. R. R. Tolkien - Der Hobbit (Narrated by Gert Heidenreich und Rufus Beck Reimagined) German M4B", true ],
      [ "J. R. R. Tolkien - Der Hobbit (Narrated by Gert Heidenreich et Marie Martin) German M4B", false ],
      [ "J. R. R. Tolkien - Der Hobbit [Gert Heidenreich] German M4B", false ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, german_audio_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, german_audio_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    jungle_book = Book.create!(title: "The Jungle Book", author: "Rudyard Kipling", book_type: :audiobook)
    jungle_request = Request.create!(book: jungle_book, user: @user, status: :pending, language: "en")
    [
      [ "Rudyard Kipling - The Jungle Book 1 file English M4B", false ],
      [ "Rudyard Kipling - The Jungle Book 1 file.m4b", false ],
      [ "Rudyard Kipling - The Jungle Book 2 CDs 2024 English M4B", false ],
      [ "Rudyard Kipling - The Jungle Book (2024) English M4B", false ],
      [ "Rudyard Kipling - [Part 1] The Jungle Book English M4B-NODE-xpost.m4b", true ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, jungle_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, jungle_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
    jungle_part = SearchResult.new(title: "Rudyard Kipling - The Jungle Book Part 1 English M4B", seeders: 25)
    assert_equal false, ReleaseScorer.score(jungle_part, jungle_request).breakdown[:auto_select_allowed]

    pt_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    pt_request = Request.create!(book: pt_book, user: @user, status: :pending, language: "pt")
    [
      [ "J. R. R. Tolkien - The Hobbit EPUB-PT", false ],
      [ "J. R. R. Tolkien - The Hobbit EPUB-PT.zip", false ],
      [ "J. R. R. Tolkien - The Hobbit EPUB PT 2024", false ],
      [ "J. R. R. Tolkien - The Hobbit EPUB PT (2024)", false ],
      [ "J. R. R. Tolkien - The Hobbit EPUB-PT01-xpost.epub", true ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, pt_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, pt_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    carry_on_ebook = Book.create!(title: "Carry On", author: "Rainbow Rowell", book_type: :ebook)
    carry_on_ebook_request = Request.create!(book: carry_on_ebook, user: @user, status: :pending, language: "en")
    carry_on_audio = Book.create!(title: "Carry On", author: "Rainbow Rowell", book_type: :audiobook)
    carry_on_audio_request = Request.create!(book: carry_on_audio, user: @user, status: :pending, language: "en")
    [
      [ carry_on_ebook_request, "Rainbow Rowell - [Simon Snow 01] - Carry On English EPUB", false ],
      [ carry_on_ebook_request, "Rainbow Rowell - [Simon Snow 01] - Carry On English EPUB-NODE-xpost.epub", false ],
      [ carry_on_ebook_request, "Rainbow Rowell - Carry On and [Simon Snow 01] English EPUB", true ],
      [ carry_on_ebook_request, "Rainbow Rowell - Carry On and English EPUB-NODE-xpost.epub [Simon Snow 01]", true ],
      [ carry_on_audio_request, "Rainbow Rowell - [Simon Snow 01] - Carry On English M4B", false ],
      [ carry_on_audio_request, "Rainbow Rowell - [Simon Snow 01] - Carry On English M4B-NODE-xpost.m4b", false ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25, provider_payload: { "series" => "Simon Snow" })
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    discworld_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    discworld_ebook_request = Request.create!(book: discworld_ebook, user: @user, status: :pending, language: "en")
    discworld_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
    discworld_audio_request = Request.create!(book: discworld_audio, user: @user, status: :pending, language: "en")
    [
      [ discworld_audio_request, "Terry Pratchett - [01-03 files] The Colour of Magic English M4B-NODE-xpost.m4b", true ],
      [ discworld_audio_request, "Terry Pratchett - [01]-[03 files] The Colour of Magic English M4B-NODE-xpost.m4b", true ],
      [ discworld_audio_request, "Terry Pratchett - [3 files] The Colour of Magic English M4B-NODE-xpost.m4b", false ],
      [ discworld_audio_request, "Terry Pratchett - [Discworld 01], [03 files] The Colour of Magic English M4B-NODE-xpost.m4b", false ],
      [ discworld_audio_request, "Terry Pratchett - The Colour of Magic Discworld 01, 3 files English M4B", false ],
      [ discworld_audio_request, "Terry Pratchett - The Colour of Magic [Discworld] [01] (3 files) English M4B", false ],
      [ discworld_audio_request, "Terry Pratchett - The Colour of Magic Discworld 01, 8.5 hrs English M4B", false ],
      [ discworld_audio_request, "Terry Pratchett - The Colour of Magic [Discworld 01-03 files] English M4B", true ],
      [ discworld_ebook_request, "Terry Pratchett - [01-03 files] The Colour of Magic English EPUB-NODE-xpost.epub", true ],
      [ discworld_ebook_request, "Terry Pratchett - [01]-[03 files] The Colour of Magic English EPUB-NODE-xpost.epub", true ],
      [ discworld_ebook_request, "Terry Pratchett - [3 files] The Colour of Magic English EPUB-NODE-xpost.epub", false ],
      [ discworld_ebook_request, "Terry Pratchett - [Discworld 01], [03 files] The Colour of Magic English EPUB-NODE-xpost.epub", false ],
      [ discworld_ebook_request, "Terry Pratchett - The Colour of Magic Discworld 01, 3 files English EPUB", false ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    blank_discworld_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", book_type: :ebook)
    blank_discworld_ebook_request = Request.create!(book: blank_discworld_ebook, user: @user, status: :pending, language: "en")
    blank_discworld_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", book_type: :audiobook)
    blank_discworld_audio_request = Request.create!(book: blank_discworld_audio, user: @user, status: :pending, language: "en")
    [
      [ blank_discworld_audio_request, "Terry Pratchett - [Discworld 01], [03 files] The Colour of Magic English M4B", false ],
      [ blank_discworld_audio_request, "Terry Pratchett - The Colour of Magic [Discworld 01], [03] English M4B", true ],
      [ blank_discworld_ebook_request, "Terry Pratchett - [Discworld 01], [03 files] The Colour of Magic English EPUB", false ],
      [ blank_discworld_ebook_request, "Terry Pratchett - The Colour of Magic [Discworld 01], [03] English EPUB", true ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    sorceleur_ebook = Book.create!(title: "Le Dernier Vœu", author: "Andrzej Sapkowski", series: "Le Sorceleur", series_position: "1", book_type: :ebook)
    sorceleur_ebook_request = Request.create!(book: sorceleur_ebook, user: @user, status: :pending, language: "fr")
    sorceleur_audio = Book.create!(title: "Le Dernier Vœu", author: "Andrzej Sapkowski", series: "Le Sorceleur", series_position: "1", book_type: :audiobook)
    sorceleur_audio_request = Request.create!(book: sorceleur_audio, user: @user, status: :pending, language: "fr")
    hp_audio = Book.create!(title: "Harry Potter and the Sorcerer's Stone", author: "J. K. Rowling", series: "Harry Potter", series_position: "1", book_type: :audiobook)
    hp_audio_request = Request.create!(book: hp_audio, user: @user, status: :pending, language: "en")
    [
      [ sorceleur_ebook_request, "Andrzej Sapkowski - Le Dernier Vœu [Le Sorceleur] [01] (3 files) French EPUB", false ],
      [ sorceleur_audio_request, "Andrzej Sapkowski - Le Dernier Vœu Le Sorceleur 01, 8,5 hrs French M4B", false ],
      [ hp_audio_request, "J. K. Rowling - Harry Potter and the Sorcerer's Stone [Harry Potter] [01] (3 files) English M4B", false ],
      [ hp_audio_request, "J. K. Rowling - Harry Potter and the Sorcerer's Stone English M4B [Harry Potter] [02]", true ],
      [ hp_audio_request, "J. K. Rowling - Harry Potter and the Sorcerer's Stone English M4B-NODE-xpost.m4b [Harry Potter] [02]", true ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    hobbit_ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    hobbit_ebook_request = Request.create!(book: hobbit_ebook, user: @user, status: :pending, language: "en")
    hobbit_audio = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "1", book_type: :audiobook)
    hobbit_audio_request = Request.create!(book: hobbit_audio, user: @user, status: :pending, language: "en")
    [
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit [Middle-Earth 01] [MiddleEarth 02] English EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Middle-Earth 01] [MiddleEarth 02]", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit [Middle-Earth 01] English EPUB-xpost.epub [MiddleEarth 02]", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit [The Middle Earth 01] English EPUB-NODE-xpost.epub [TheMiddleEarth 02]", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit [The Middle Earth 01] [TheMiddleEarth 02] English EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - [Middle-Earth 01] [MiddleEarth 01] - The Hobbit English EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - [Middle-Earth 01] [MiddleEarth 01] - The Hobbit English EPUB-xpost.epub", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - [The Middle Earth 01] [TheMiddleEarth 01] - The Hobbit English EPUB-NODE-xpost.epub", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [01, 03 files] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] (01, 03 files) English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [#{" " * 17}01, 03 files] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [01,#{" " * 24}03 files] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [.01,.03.files] English M4B-xpost.m4b", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [01] (3 files) English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 01], [03 files] English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 01] - [3 files] English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 01] - (8.5 hrs) English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01], [03 files]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b, [Middle Earth 01] [03 files]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01]; [03 files]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01] \u2011 [03 files]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01] - [03 files]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [01] - [03 files]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [01], - [03 files]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [01, single file] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 01] English M4B [64]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 01] English [M4B] [64]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 01] English [64] M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01] [M4B] [64]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01] [64] [M4B]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01] [M4B], [64]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [64] [M4B]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 64] [M4B]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01] [M4B] [Book 64]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 64] M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [64] M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 01] English M4B [Book 64]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 01] English M4B [64] [02]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] English M4B [64]", true ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    hobbit_audio_pos2 = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "2", book_type: :audiobook)
    hobbit_audio_pos2_request = Request.create!(book: hobbit_audio_pos2, user: @user, status: :pending, language: "en")
    [
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth I] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth I]", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth II] English M4B", false ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth II]", false ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b [Middle Earth] [02, 1 file]", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b [Middle Earth] [02 - 1 file]", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [02, - 1 file]", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b [Middle Earth] [02] – [1 file]", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b [Middle Earth] [02/1 file]", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [02, 1 file] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [02, single file] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [II] - [03 files] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth II-03 files] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [II] [03 files] English M4B", false ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [1/1 file] English M4B", false ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [1 of 1 file] English M4B", false ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [1/1 – file] English M4B", false ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [1 of 1 – file] English M4B", false ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [1/2 – file] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth] [02 - to 1 file] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [1/2 file] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [2/1 file] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [2024-08-03] English M4B", false ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 02] [2024-08-03]", false ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [2024-02-30] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [02\u201303] English M4B", true ],
      [ hobbit_audio_pos2_request, "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b [Middle Earth] [02] [1 file]", false ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    hobbit_roman_one = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "I", book_type: :audiobook)
    hobbit_roman_one_request = Request.create!(book: hobbit_roman_one, user: @user, status: :pending, language: "en")
    hobbit_roman_16 = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "XVI", book_type: :audiobook)
    hobbit_roman_16_request = Request.create!(book: hobbit_roman_16, user: @user, status: :pending, language: "en")
    hobbit_neg_one = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "-1", book_type: :audiobook)
    hobbit_neg_one_request = Request.create!(book: hobbit_neg_one, user: @user, status: :pending, language: "en")
    hobbit_vol_neg_one = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "Volume -1", book_type: :audiobook)
    hobbit_vol_neg_one_request = Request.create!(book: hobbit_vol_neg_one, user: @user, status: :pending, language: "en")
    hobbit_book_neg_one = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "Book -1", book_type: :audiobook)
    hobbit_book_neg_one_request = Request.create!(book: hobbit_book_neg_one, user: @user, status: :pending, language: "en")
    hobbit_neg_half = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "-0.5", book_type: :audiobook)
    hobbit_neg_half_request = Request.create!(book: hobbit_neg_half, user: @user, status: :pending, language: "en")
    hobbit_comma_dec = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "1,5", book_type: :audiobook)
    hobbit_comma_dec_request = Request.create!(book: hobbit_comma_dec, user: @user, status: :pending, language: "en")
    [
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth I] English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth I]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth\u2011I]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [I]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth #\u22121]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book -1]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Vol. #-1]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book #\u22121]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth\u22121]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book.#-1]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth T #-1]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth T.#-1]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Том #-1]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book.#-1] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth T #-1] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth - 01] English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth-01] English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book-1] English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Vol.-1] English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth T.-1] English M4B", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book 01,00]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book 01,00] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book 1,00] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 08,64kbps]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 08,64kbps] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 08,25 min]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 08,25 min] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 8,25 min]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 8,64kbps]", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01,64kbps]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01,25 min]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01, 8,5 hrs]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [8,5 hrs]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [8,0 hrs]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [١٢,٥ hrs]", false ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Disc 02,64kbps] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Disc 02,25 min] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Disc] [02,25 min] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Disc] [٠٢,٢٥ min] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Disc] [০২,২৫ min] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book ٠١,٠٠] English M4B", true ],
      [ hobbit_audio_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book ০১,০০] English M4B", true ],
      [ hobbit_roman_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth II]", true ],
      [ hobbit_roman_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 02]", true ],
      [ hobbit_roman_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01]", false ],
      [ hobbit_roman_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth I]", false ],
      [ hobbit_roman_16_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book XVI] English M4B", false ],
      [ hobbit_roman_16_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book XVI]", false ],
      [ hobbit_roman_16_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 16]", false ],
      [ hobbit_roman_16_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 17]", true ],
      [ hobbit_neg_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01]", true ],
      [ hobbit_neg_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth #\u22121]", false ],
      [ hobbit_neg_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book -1]", false ],
      [ hobbit_neg_one_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book -1] English M4B", false ],
      [ hobbit_neg_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book.#-1]", false ],
      [ hobbit_neg_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth T #-1]", false ],
      [ hobbit_neg_one_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book.#-1] English M4B", false ],
      [ hobbit_neg_one_request, "J. R. R. Tolkien - The Hobbit [Middle Earth T #-1] English M4B", false ],
      [ hobbit_vol_neg_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01]", true ],
      [ hobbit_book_neg_one_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01]", true ],
      [ hobbit_neg_half_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 0.5]", true ],
      [ hobbit_comma_dec_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01]", true ],
      [ hobbit_comma_dec_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth \u22121.5]", true ],
      [ hobbit_comma_dec_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 1.5]", false ],
      [ hobbit_comma_dec_request, "J. R. R. Tolkien - The Hobbit [Middle Earth 1,5] English M4B", false ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    fr_hobbit = Book.create!(title: "Le Hobbit", author: "J. R. R. Tolkien", series: "Terre du Milieu", series_position: "1,5", book_type: :audiobook)
    fr_hobbit_request = Request.create!(book: fr_hobbit, user: @user, status: :pending, language: "fr")
    hobbit_105 = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "1.05", book_type: :audiobook)
    hobbit_105_request = Request.create!(book: hobbit_105, user: @user, status: :pending, language: "en")
    dresden_book = Book.create!(title: "Storm Front", author: "Jim Butcher", series: "The Dresden Files", series_position: "01", book_type: :audiobook)
    dresden_request = Request.create!(book: dresden_book, user: @user, status: :pending, language: "en")
    [
      [ fr_hobbit_request, "J. R. R. Tolkien - Le Hobbit [Terre du Milieu Tome 1,5] French M4B", false ],
      [ fr_hobbit_request, "J. R. R. Tolkien - Le Hobbit [Terre du Milieu Tome 1.5] French M4B", false ],
      [ fr_hobbit_request, "J. R. R. Tolkien - Le Hobbit [Terre du Milieu Tome 1, 5] French M4B", true ],
      [ hobbit_105_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book 01,05]", true ],
      [ hobbit_105_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book ٠١,٠٥]", true ],
      [ hobbit_105_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book ০১,০৫]", true ],
      [ hobbit_105_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book ٠١,٠٥] English M4B", true ],
      [ hobbit_105_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book 1,05] English M4B", false ],
      [ hobbit_105_request, "J. R. R. Tolkien - The Hobbit [Middle Earth Book ١,٠٥] English M4B", false ],
      [ dresden_request, "Jim Butcher - Storm Front [The Dresden Files] [2024-08-03] English M4B", false ],
      [ dresden_request, "Jim Butcher - Storm Front English M4B-NODE-xpost.m4b [The Dresden Files] [2024-08-03]", false ],
      [ dresden_request, "Jim Butcher - Storm Front [The Dresden Files] [Disc] [2024-08-03] English M4B", true ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    hobbit_plain_audio = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", narrator: "Andy Serkis", book_type: :audiobook)
    hobbit_plain_audio_request = Request.create!(book: hobbit_plain_audio, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1 of 1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]", false ],
      [ "J. R. R. Tolkien - The Hobbit [Disc 1/1] / English / M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit Disc 1 of 1 / English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Disc 1/1] / 2024 / English / M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Disc 1/1] / 64kbps / English / M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Disc 1/1] / [64 M4B]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Disc 1/1] / [128 MP3]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Disc 1/1]/[256kbps] [M4B]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]/256kbps", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]/14 files", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1/[256kbps]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Disc 1/1]/[64 M4B]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Disc 1/1] / [M4B 64]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Disc 1/1]/[128 MP3]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [14 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / 14 files", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]/[14 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]/14 tracks", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1/[14 tracks]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [19 chapters]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [12:34:56]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / 12:34:56", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2024-08]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [03/08/2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [1 disc]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [12:34:56] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [2024-08] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 disc] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2024-08-03]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 7,5 hours]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - 2024 - 01:05]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [English] [1 CD] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [128 kbps] [1 CD] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD 1 of 1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1 of 1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] [1 of 1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [1 of 1 Disc]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Disc 1 of 1", false ],
      [ "J. R. R. Tolkien - The Hobbit Disc 1 of 1 English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1", false ],
      [ "J. R. R. Tolkien - The Hobbit Disc 1/1 English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B CD 1 of 1", false ],
      [ "J. R. R. Tolkien - The Hobbit CD 1 of 1 English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B File 1 of 1", false ],
      [ "J. R. R. Tolkien - The Hobbit File 1 of 1 English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Disc 1 of 1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CD] [1 of 1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [1 of 1 Disc]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1 of 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1 of 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Disc 1/1 of 2] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1 of 2", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1 [of 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] of 2", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [of 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] of [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [of: 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [of] [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1 [/2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [1 of 1 Disc] of 2", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1/2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1/2024]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]/2024/2", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / 2024 / 2", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2024] / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / 64 kbps / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2/4 files]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [Chapter 19]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [19 chapters] / [25 chapters]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2 tracks] / [4 tracks]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] / [25 tracks]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [14 tracks] [25 tracks]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [2] / [Track]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [02] - Track", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [12:34:56] / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2024-08] / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [03/08/2024] / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [1 disc] / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2 discs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [1 disc] [2 discs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [1 CD] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 Tracks - 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - 2024 - 99]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - 2024 - 01:05 - 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks English 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [1.14 tracks]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [English] [2 CDs] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [128 kbps] [2 CDs] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [English 2024] [2 CDs] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [English 2024] [1 CD] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [1 CD] English [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [1 CD] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [File 1/1] / [14 files] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Track 1/1] / [14 tracks] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [14 files] / [File 1/1] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [14 tracks] / [Track 1/1] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [2 CDs] / [Disc 1/1] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [File 1/1] / [1 file] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Track 1/1] / [1 track] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [14 files] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [14 tracks] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Single File] [14 files]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - English - II]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - English - A]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks / [02]]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] / [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] / [II]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - English]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks / [2024]]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - Unabridged - M4B - 64]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - Unabridged - M4B - 64 - 128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Multi File] [14 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Multi-File] [14 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [14 files] [Multi File]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [14]", true ],
      [ "[1/1] - J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] [1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] [File 1/1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] [Disc 1/1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Single File] [1000 files] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Single File] [1000files] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Single File] [2024 files] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Single File] [1 file] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [3 CDs] [12:34:56 CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [3 CDs] [12:34:56] [CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [3 CDs] [2024 CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [3 CDs] [2024-08-03 CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [3 CDs] [08/2024 CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [2024 CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2024 CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [2024 CD] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [2024 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [MP3 CD] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 \u2014[MP3 CD] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 \u2014[12:34:56 CD] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Audio CD] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Audio CDs] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [MP3 CDs] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [MP3 CDs] [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Audio CDs] [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [2024 CDs] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [1/1] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 of 1] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] / [1/1] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File]/[1/1] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] \u2044 [1/1] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 of 1] [14 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [1 of 1] [14 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [1/1] [14 files]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] / [1/1] [14 files]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 of 1] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [1 of 1] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [14 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2 CDs] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [File] [14 files] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [MP3 CDs] [2 CDs] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [MP3 CD] [2 CDs] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [Audio CDs] [2 CDs] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.m4b [MP3 CDs] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [1000 files] [2 CDs] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [MP3 CD] [2] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [MP3 CDs] [2] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [File 1/1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [1/1 File]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [File 1 of 1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] / [Disc 1/1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [File 1/1] [14 files]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] / [Disc 1/1] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Disc] [1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 CD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [1 file] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 CD Retail]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 file Retail]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 CD Retail 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 CD Retail / 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 file Retail 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [File 1/1] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [2 CDs Retail] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [2 CDs Retail]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs Retail] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs Retail 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2024-01-07 Retail] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs Retail]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2024-01-07 Retail]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [Retail 2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [Retail 2024] + [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [Retail 2024] & [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / Retail 2024 + 02", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs VBR 128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [File 1/1] / [2 CDs VBR 128] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs VBR 128 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs VBR 128 64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [14 tracks WEB-DL 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file WEB-DL 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file WEB-DL 02].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [1 file WEB-DL 02] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] + [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [02].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [MP3] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [128] [MP3]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [VBR] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [MP3] [128].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [MP3] [128] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [MP3] [128] [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [File 1/1] / [2 CDs VBR 128] [64 VBR] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs VBR 128] + [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [128 VBR] [64 VBR] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [128 VBR].zip [64 VBR] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [128 VBR].zip [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [128 VBR] [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [128 VBR] MP3.zip [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [128 VBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [128 VBR] MP3.zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [128 VBR] [64 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR 64 files", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR [64 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] [M4B] 64 files [128 VBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR 64", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR 64 VBR", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR 64 CDs", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR 64 files 32 VBR", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Chapters] [128 VBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Chapters] [128] [MP3]", false ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Chapters 5] [128 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Chapters 128 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Chapters] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Disc 1/1] [128 VBR] 64 chapters [2025]", false ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [64 chapters] [2025]", false ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 Chapters 5 [2025]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 Chapter 5 [2025]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 Chapters [2025]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Chapters] [2025]", false ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 64 chapters 02", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [128] [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [64 VBR] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [128] [64] [VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [128] - [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [\u0661\u0662\u0668] [\u0666\u0664 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [\uFF11\uFF12\uFF18] [\uFF16\uFF14 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [128] [64 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [128] [64 files] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [1] [64 VBR] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [1] [2] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Audio CD] [2025 128 MP3]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Disc] [2025 128 MP3]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Audio CD] [2025 128 VBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Audio CD] [2025 MP3 128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Audio CD] [2025 128 kbps MP3]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Audio CD] [2025 128 MP3 64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Audio CD] [2025 5 MP3]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Chapters 5] [2025 128 MP3]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128] [64 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [128] [64 files] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE.zip [128] [64 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English-xpost.m4b [128] [64 files]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128] [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128] [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-StudyGuide-xpost.m4b [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B (Audio CD 2024)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 CD 2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024 Unabridged]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Audio CD 2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Bonus CD 2024]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3 \u2212128] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 \u2212128 MP3] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3 -128] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 -128 MP3] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3 + 128] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3 128] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 128 MP3] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3 - 128] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3-128] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [MP3 \u2212128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 \u2212128 CD] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 \u2212128] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [\u2212128 MP3] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 \u2212128] [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 -128] [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 128] [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 \u2212128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] 02", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024 Unabridged] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [128 VBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3: 128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3, 128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3: 128] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3, 128] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3: -128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3, \u2212128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD 2024", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD - 2024", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024)", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD [2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English from CD 2001 M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) retail M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English from CD 2001 retail M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 retail [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English from CD 2001 MP3 retail [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 retail [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [retail] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 (retail) [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [retail] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [retail] [128] [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 | [retail] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 -> [retail] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [retail |] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 [retail ->] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 (retail ->) [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [retail ⇒] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [| retail] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 ->] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 | retail] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 -> retail] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) [MP3 -> retail] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 retail] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [retail | MP3] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 1,5 hours] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) [MP3 1,5 hours] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [retail | MP3 1,5 hours] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 | retail 1,5 hours] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 -> retail [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 => retail [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 ⇒ retail [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 | retail [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 retail [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD 2001 MP3 retail [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 retail [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 | retail [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 -> retail [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 => retail [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 ⇒ retail [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 -> 128", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) [02] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD 2001 [02] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) retail [02] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD 2001 retail [02] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English from CD (2001) [retail] [02] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD 2024 [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD - 2024 [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024) [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD 2", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD - 2", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2)", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024) [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD [2024] [128 VBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024) [2 CDs].m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD [2024] [128 VBR] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD 2024 [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD - 2024 [128 VBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD [2024] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [-2 CDs] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [\u22122 CDs] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 -128kbps] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 \u2212128kbps] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [-2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 -128kbps]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 \u2212128kbps]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [2 CDs] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 128kbps] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3-128kbps]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 - 128kbps]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [M4B], [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [M4B], [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 + 128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 + 128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024 MP3 + 128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024-01-02) [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024-01-02) [128 VBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024-01-02) [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (01/02/2024) [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD (01/02/2024) [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD [2024-01-02] [128 VBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Audio CD [2024-01-02] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [64 CBR]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [64 CBR] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [64 CBR] [128 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 \u0661\u0662\u0668]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 \u0967\u0968\u096e]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [-2 tracks]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [\u22122 tracks]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [-1 file]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [\u22121 file]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [-2 Tracks] [Middle Earth 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [2 tracks]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3\u2212128kbps]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 \u2212.5 hours]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 -.5 hours]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 | 128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [M4B] | [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 | 128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [M4B] | [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [MP3 | 128 kbps]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [128 VBR] [64 VBR] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [128 VBR] MP3-NODE [64 VBR] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 128 VBR 64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks Retail 128 VBR 64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 128 VBR] [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 128] [VBR] [64 VBR]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 128] / [M4B]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 128] / [M4B] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 128] / [M4B] [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks M4B] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks M4B] 128", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [14 tracks M4B] 128 [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [M4B] 128", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [M4B] / 128", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [128] / [M4B]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] 128 / [M4B]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [128] / [M4B]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [File 1/1] [M4B] / 128", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [M4B] 128 [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [M4B] 128 02", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [M4B] 128 [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [128] / [M4B] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [128] / [M4B] [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] 128 [M4B Retail 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] 128 / [M4B Retail 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth \u0660\u0661] English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [128 VBR] [Andy Serkis].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [128 VBR] [Bonus].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [64 files] [128 VBR] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] of 8 hours", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] of 8 hours 30 minutes", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] of 128 kbps", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] of 2", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] of 8 hours [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [English 2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / Retail 2024", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2024 Retail]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1]/2024", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / Retail 2024 [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file + 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file & 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file Retail + 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file + 02].zip", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 track]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [14 tracks]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 track].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [1 track] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.m4b [CD] [14 tracks]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [14 tracks + 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2 track]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [02 Retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [1 file Retail 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [1 file Retail]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [14 files Retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [Middle Earth 01]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [2024 1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2024 1 file] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2024 1 file].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.m4b [CD] [2024 1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 1 file 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 14 tracks]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 14 tracks 02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 128 kbps]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2024 2 CDs] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2024 2 CDs].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.m4b [CD] [2024 2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 2 CDs 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 128 kbps 01]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 CD] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 file] [14 files]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2 CDs Retail] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2 CDs Retail].zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.m4b [CD] [2 CDs Retail]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [1 CD Retail] [AABBCCDD]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2 Retail] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1/1] [2 CDs]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1 Disc]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [MP3 CD] [2024]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [MP3 CD] [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [1000 files] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [12:34:56 CD] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [2024-08-03 CD] [2 CDs]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [12:34:56] / [2] [AABBCCDD]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [12:34:56]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2024-08-03] / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1 / 1 / 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1/2", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD] [1 of 2]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [1 of 2 Disc]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Disc 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [CD 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [File 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapter 1 of 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapter] [1 of 1]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Chapters 1 of 1]", true ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, hobbit_plain_audio_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, hobbit_plain_audio_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    [
      "J. R. R. Tolkien - The Hobbit English M4B [Book 1 of 1]",
      "J. R. R. Tolkien - The Hobbit English M4B [Part 1 of 1]",
      "J. R. R. Tolkien - The Hobbit English M4B [Vol 1 of 1]"
    ].each do |release_title|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, hobbit_plain_audio_request)
      assert_equal false, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    hobbit_pos_two = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "2", book_type: :audiobook)
    hobbit_pos_two_request = Request.create!(book: hobbit_pos_two, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] Disc 1 of 1 English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2024] / English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [14 files] / [M4B]", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2 files] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [1 file] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1]/14 tracks English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] Disc 1/1/[14 tracks] English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2024] / [2] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2024] / [English] / [2] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [14 files] / [M4B] / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [14 files] / M4B / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [14 files] / MP3 / [2]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / M4B / [2 files] / [4 files]", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [1 file] / [2 files] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2 files] / [1 file] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [single file] / [2 files] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1 / 2 files / 4 files] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2 files] / [4 files] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / 64 kbps / [2] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] Disc 1/1 English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] CD 1 of 1 English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] File 1 of 1 English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 03] Disc 1 of 1 English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] Disc 1 of 2 English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] Disc 1/1 [of 2] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] of 2 English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] [of: 2] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] of [2] English M4B", true ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, hobbit_pos_two_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, hobbit_pos_two_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end

    rules_book = Book.create!(title: "12 Rules for Life", author: "Jordan Peterson", book_type: :audiobook)
    rules_request = Request.create!(book: rules_book, user: @user, status: :pending, language: "en")
    date_title_book = Book.create!(title: "11/22/63", author: "Stephen King", book_type: :audiobook)
    date_title_request = Request.create!(book: date_title_book, user: @user, status: :pending, language: "en")
    on_writing_book = Book.create!(title: "On Writing", author: "Stephen King", book_type: :audiobook)
    on_writing_request = Request.create!(book: on_writing_book, user: @user, status: :pending, language: "en")
    shining_book = Book.create!(title: "The Shining", author: "Stephen King", narrator: "Campbell Scott", book_type: :audiobook)
    shining_request = Request.create!(book: shining_book, user: @user, status: :pending, language: "en")
    [
      [ rules_request, "Jordan Peterson - [Disc 1/1] - 12 Rules for Life English M4B", false ],
      [ rules_request, "Jordan Peterson - [Disc 1/1] / [2] - 12 Rules for Life English M4B", true ],
      [ date_title_request, "Stephen King - [Disc 1/1] - 11/22/63 English M4B", false ],
      [ on_writing_request, "Stephen King - On Writing English MP3 [Read by the Author]", false ],
      [ on_writing_request, "Stephen King - On Writing English MP3 [Narrated by the Author]", false ],
      [ on_writing_request, "Stephen King - On Writing English MP3 [Read by the Author] [Unabridged]", false ],
      [ on_writing_request, "Stephen King - On Writing English MP3 [Read by the Author and a New Ending]", true ],
      [ shining_request, "Stephen King - The Shining English M4B-xpost.m4b / [Doctor Sleep]", true ],
      [ shining_request, "Stephen King - The Shining English M4B-xpost.m4b \u2044 [Doctor Sleep]", true ],
      [ shining_request, "Stephen King - The Shining English M4B [AABBCCDD] / [Doctor Sleep]", true ],
      [ shining_request, "Stephen King - The Shining English M4B [AABBCCDD] \u2044 [Doctor Sleep]", true ],
      [ shining_request, "Stephen King - The Shining English M4B-xpost.m4b / [AABBCCDD] [Doctor Sleep]", true ],
      [ shining_request, "Stephen King - The Shining English M4B-xpost.m4b / [Middle Earth 01]", true ],
      [ shining_request, "Stephen King - The Shining English M4B-xpost.m4b [Campbell Scott]", false ],
      [ shining_request, "Stephen King - The Shining English M4B [AABBCCDD] [Campbell Scott]", false ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "\u092e\u0927\u094d\u092f \u092a\u0943\u0925\u094d\u0935\u0940", book_type: :ebook), user: @user, status: :pending, language: "hi"),
        "J. R. R. Tolkien - [\u092e\u0927\u094d\u092f \u092a\u0943\u0925\u094d\u0935\u0940 01] - The Hobbit Hindi EPUB",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "\u092e\u0927\u094d\u092f-\u092a\u0943\u0925\u094d\u0935\u0940", book_type: :ebook), user: @user, status: :pending, language: "hi"),
        "J. R. R. Tolkien - [\u092e\u0927\u094d\u092f-\u092a\u0943\u0925\u094d\u0935\u0940 01] - The Hobbit Hindi EPUB",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook), user: @user, status: :pending, language: "hi"),
        "J. R. R. Tolkien - The Hobbit Hindi EPUB + [\u092e\u0927\u094d\u092f \u092a\u0943\u0925\u094d\u0935\u0940 01]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit | [Silmarillion 01] English EPUB",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English EPUB \u2192 [Peter Pan 02]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English EPUB ~ [Peter Pan 02]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English EPUB [Chapters 64 CBR]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English EPUB-NODE-xpost.epub [CBR 64]",
        true
      ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English [MP3 | 128].m4b", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English [M4B] | [64].m4b", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English [MP3 | 128 kbps].m4b", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit | [Peter Pan] English M4B", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b | [Silmarillion 01]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [AABBCCDD] | [Peter Pan]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [64] [CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [CBR] [64]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [2 CDs] [64] [CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [2 CDs] [64] [CBR].m4b", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] [64] [CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] [CBR] [64]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [64] [CBR] [128 VBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] [64] [CBR] [128 VBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [2 CDs] [64] [CBR] [128 VBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B (1/1) [64] [CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B (1/1) [64] [CBR] [128 VBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024], [64 CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024]; [64 CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024], [CBR 64]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] | [64 CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [CBR 64] | [Audio CD 2024]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024], [64].m4b", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024]; [64].m4b", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024], [64] [CBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Audio CD 2024], [64 CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Audio CD 2024], [64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Audio CD 2024] | [64 CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE [Audio CD 2024] | [64 CBR].m4b", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Audio CD 2024] | [CBR 64]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 CBR] | [Audio CD 2024]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Audio CD 2024] | [64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE [64] | [MP3].m4b", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [MP3 64 | 128 kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 MP3 | 128 kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128 kbps | 64 MP3]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128 kbps | MP3 64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64 MP3 | 128 kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [128 kbps | 64 MP3]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [2024], [64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [2024]; [64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE [2024], [64].m4b", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English [2024], [64].m4b", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64], [CBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64]; [CBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64], [2024]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64], [CBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [2024], [64 CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 CBR], [2024]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE [2024], [64 CBR].m4b", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [2024-05-12], [64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [2024-05-12], [64 CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Unabridged] | [ABCDEF12] [Peter Pan]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Unabridged]#{'_' * 96}| [ABCDEF12] [Peter Pan]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Unabridged]#{"\u2014 " * 31}| [ABCDEF12] [Peter Pan]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64]#{'_' * 96}| [ABCDEF12] [CBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] [ABCDEF12] | [DEADBEEF]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] [ABCDEF12] | [DEADBEEF],", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] [ABCDEF12] | [DEADBEEF] / [123456AB]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] / [ABCDEF12] | [DEADBEEF]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 CBR] [ABCDEF12] | [DEADBEEF],", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE 96 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Unabridged] [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Andy Serkis] [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps [Andy Serkis] [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps [Andy Serkis].m4b", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps [Andy Serkis].zip", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps [Middle Earth 01] [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps [Andy Serkis]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE -96kbps [Andy Serkis] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps / [Andy Serkis] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS 96kbps [Andy Serkis] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED.zip", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-CHAPTERED.zip", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED01 [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED01-xpost.m4b", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTER01 [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED-CHAPTERS.zip", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDCHAPTERED.zip", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR 64~96kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR 64~96kb/s", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR 64 ~ 96 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [64~96 kbps]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [64~96 kb/s]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR 64~96kbps [Andy Serkis]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [64~96 kbps] [Middle Earth 01]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 [VBR] [64~96 kbps]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 [VBR] [64~96 kb/s]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64~96 kb/s", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64~96 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64-96kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64 - 96 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64-96 kb/s", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 63~96 kb/s", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 16~512 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [63-96kbps]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [96-64kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [64-64kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [64-999kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [15-64kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [96 - 64 kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 63~96 kb/s [128 VBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [96-64kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [64-64kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [64-999kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 64~96 kb/s", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 96~64 kb/s", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 96-64kbps", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64~96 kb/s [128 VBR]", true ],
      [
        Request.create!(book: Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "[01/12] - 'Brandon Sanderson - The Way of Kings' MP3-NODE-xpost.mp3 VBR 64~96 kb/s",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "[01/12] - 'Brandon Sanderson - The Way of Kings' MP3-NODE-xpost.mp3 VBR 64~96 kbps",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "[01/12] - 'Brandon Sanderson - The Way of Kings' MP3-NODE-xpost.mp3 64~96 kb/s",
        false
      ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR 64~96", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 64~96kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 64~96kb/s", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR 96~64kbps", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR 64~96kbps [128 VBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Andy Serkis].m4b", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Andy Serkis].zip", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Middle Earth 01] [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps / [Andy Serkis] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps | [Andy Serkis] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS 96 kbps [Andy Serkis] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE -96 kbps [Andy Serkis] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 64 [Andy Serkis] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Andy Serkis]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps (retail).zip", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE [Unabridged] 96 kbps [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost 96 kbps [Unabridged] [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps (retail)", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS 96 kbps [Unabridged] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE -96 kbps [Unabridged] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [64] [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-CHAPTERS 96 kbps", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE -96 kbps", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE 96 kbps (retail)", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Unabridged] \u2192 [Peter Pan]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [Unabridged] ~ [Peter Pan]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 [64],\v[2024]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 [64],\f[2024]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 [64], [2024)", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64 CBR | + English]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [English + | CBR 64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] [ABCDEF12], [DEADBEEF]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 CBR] [ABCDEF12] | [DEADBEEF]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64], [Andy Serkis]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64], [Middle Earth 02]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64], [Illustrated by Alan Lee]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64], [75th Anniversary Edition]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64], [10h 30m]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64],#{' ' * 16}[2024]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64], \u2014\u2014\u2014\u2014\u2014 [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64 CBR], [Middle Earth 02]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64 CBR],#{' ' * 20}[2024]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 CBR + English]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [64 CBR & English]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [64 CBR ~ English]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [English + CBR 64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] | [ABCDEF12] [CBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CBR] | [ABCDEF12] [64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64], [ABCDEF12] [CBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CBR], [ABCDEF12] [64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] [ABCDEF12] [CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64], [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64], [978-0-14-118280-3]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64], [zip]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64 CBR], [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [64 CBR | English]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [64 CBR | Unabridged]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [CBR 64 | English]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [English | 64 CBR]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [English | CBR 64]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [64 CBR | Bonus]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [64 CBR | English | 128 kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B [128 kbps | English | 64 CBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit MP3 [64], English", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit MP3 [64]; English", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit M4B-NODE-xpost.m4b [64], English", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 | MP3]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 | 128 kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] | [MP3]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] | - [MP3]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b | - [64]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64 | MP3]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B [64 | 128 kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B 64 | MP3", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 MP3]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [MP3 | 64 kbps]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 kbps | MP3]", false ],
      [ hobbit_pos_two_request, "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth 02] | [02]", true ],
      [ hobbit_pos_two_request, "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth 02] | - [02]", true ],
      [ hobbit_pos_two_request, "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth 02], - [02]", true ],
      [ hobbit_pos_two_request, "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth 02] [02] | [MP3]", true ],
      [ hobbit_pos_two_request, "J. R. R. Tolkien - The Hobbit English [Middle Earth 02] [MP3 | 128].m4b", true ],
      [ hobbit_pos_two_request, "J. R. R. Tolkien - The Hobbit English [Middle Earth 02] [MP3 | 128 kbps].m4b", false ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "-1", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth -01] [MP3\u2212128kbps]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "-1", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth -01] [MP3 \u2212.5 hours]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "-1", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth -01] [MP3\u2212128kbps]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "-1", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth -01] [128kbps]",
        false
      ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [2024-64kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [2024-64kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR 2024-64kbps", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac VBR [1920-2048kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [2024 - 64 kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [2024 - 64 kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR 2024 - 64 kbps", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 2024 - 64 kbps", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac VBR 1920 - 2048kbps", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 1920 - 2048kbps VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac - 1920 - 2048kbps VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac  - 1920 - 2048kbps VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac  - 1920 - 2048kbps - VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac - 1920 - 2048kbps / VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1920 - 2048 kb/s - VBR [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 1920 - 2048kbps FLAC VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac - 1920 - 2048kbps - VBR_FLAC", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac - 1920 - 2048kbps - FLAC_VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit FLAC-NODE-xpost.flac - 1920 - 2048kbps - [English] - VBR_FLAC", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit FLAC-NODE-xpost.flac - 1920 - 2048kbps - English - VBR FLAC", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC 640-960kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC 640 - 960 kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 640-960kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac VBR 640~1100 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit FLAC-NODE-xpost.flac - 640 - 960kbps - [English] - [Unabridged] - [Audiobook] - VBR_FLAC", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit FLAC-NODE-xpost.flac - VBR_FLAC - [English] - [Unabridged] - [Audiobook] - 640 - 960kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook WAV 640-960kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook ALAC 640-960kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook ALAC 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook WAV-NODE-xpost.wav 640-960kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook ALAC-NODE-xpost.m4a 640-960kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A 640-960kbps VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from ALAC) 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from_ALAC) 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from.ALAC) 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from-ALAC) 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A (ALAC.to.M4A) 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from [ALAC]) 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from FLAC/ALAC) 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A.from.FLAC.and.ALAC 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A.from.FLAC.ALAC 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A from FLAC ALAC 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A from_FLAC_ALAC 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A from-FLAC-ALAC 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC] and WAV ALAC 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC/ALAC] 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC/ALAC, retail] 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC | ALAC] 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [M4B] | [ALAC] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from [M4B] | [MP3] 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [M4B] and [ALAC] 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A [retail ALAC] to M4A 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A (retail ALAC) to M4A 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A [ALAC, retail] to M4A 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A [retail FLAC/ALAC] source 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC -> MP3] 640-960kbps VBR.zip", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> M4A -> ALAC] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook [from FLAC -> ALAC -> MP3] 640-960kbps VBR.zip", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook [from FLAC -> M4A -> ALAC] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC -> Unknown] 640-960kbps VBR.zip", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC/MP3] 640-960kbps VBR.zip", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> M4A/ALAC] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A-source [FLAC/ALAC, retail] 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A-src [FLAC | ALAC] 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook ALAC-source [M4B] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook ALAC-source 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A ALAC-source [English] 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A-source 64-128kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A-source [FLAC/ALAC, retail] 64-128kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [M4B, retail] [ALAC] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A from (FLAC / ALAC) 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [M4B/MP3] [ALAC] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [M4B] ALAC 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from M4B [ALAC] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook ALAC.FLAC.to.M4A 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook (from M4B to ALAC) 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook [from M4B to ALAC] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook from [M4B] [ALAC] 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC] / [ALAC] 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook M4A (ALAC source) 640-960kbps VBR.m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook FLAC (from M4B) 640-960kbps VBR.flac", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook ALAC (from FLAC) 640-960kbps VBR.m4a", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook WAV VBR [1412-1600kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English Audiobook ALAC VBR [1412-1600kbps].m4a", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac VBR [1412-1600kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 640-960kbps VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit [English] - 2024 - 64 kbps - VBR MP3", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit [English] - 2024 - 64 kbps - VBR_MP3", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost  - 1920 - 2048kbps VBR [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE [ABCDEF12]  - 1920 - 2048kbps VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE - 1920 - 2048kbps VBR [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost - 1920 - 2048kbps VBR [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE [ABCDEF12] - 1920 - 2048kbps VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1920 - 2048kbps VBR [ABCDEF12]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 2024 - 64 kbps VBR", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 64 - 96 kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 2024 - 1411kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 [2024 - 64 kbps VBR]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English - 2024 - 64 kbps VBR MP3", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit [English] - 2024 - 64 kbps VBR MP3", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 [English] - 2024 - 64 kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 English - 2024 - 64 kbps VBR", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 English - 2024 - 64 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 [2024-64kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 2024~64kbps", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [2024-2025kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [2024-2025kbps]", true ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR [2024] [64kbps]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [2024] [64kbps]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 VBR (2024) - 64 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit - 2024 - 64 kbps MP3", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit [English - 2024 - 64 kbps] M4B", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English MP3 [1411kbps]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 1411kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1411kbps [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1411 kbps [ABCDEF12]", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 1411 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1411 kbps", false ],
      [ hobbit_plain_audio_request, "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1411kbps", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-NODE retail [ABCDEF12]", false ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-NODE English.zip", false ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-NODE (retail)", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-NODE retail", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS retail [ABCDEF12]", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERS English.zip", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit (Illustrated by Alan Lee, J. R. R. Tolkien, 75th Anniversary Edition) EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit (Illustrated by Alan Lee,J. R. R. Tolkien,75th Anniversary Edition) EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit (Illustrated by Alan Lee,J. R. R. Tolkien,Collector's Edition) EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit (Illustrated by Alan Lee, John Howe, 75th Anniversary Edition) EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit (Illustrated by Alan Lee,John Edward Howe,75th Anniversary Edition) EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit (75th Anniversary Edition, Illustrated by Alan Lee, J. R. R. Tolkien) EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit (Illustrated by Alan Lee, J. R. R. Tolkien, Collector's Edition) EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit (Illustrated by Alan Lee, John Edward Howe, 75th Anniversary Edition) EPUB", true ],
      [ hobbit_ebook_request, "J. R. R. Tolkien - The Hobbit (Illustrated by Alan Lee, Study Guide, 75th Anniversary Edition) EPUB", true ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: nil, book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [Middle Earth 2024-64kbps]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: nil, book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English MP3 VBR [Middle Earth 2024-64kbps]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: nil, book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [Middle Earth 96-64kbps]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "1", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit - Middle Earth 1 - 64 kbps MP3",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "1", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English Middle Earth 1 - 64 kbps VBR MP3",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "1", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English Middle Earth 2 - 64 kbps VBR MP3",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather Discworld 20 - 64 kbps VBR MP3",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather Discworld Book 20 - 64 kbps VBR MP3",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather Discworld 21 - 64 kbps VBR MP3",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather Discworld Book 21 - 64 kbps VBR MP3",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather [Discworld 20 - 64 kbps VBR] MP3",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather MP3-NODE-xpost.mp3 [Discworld 20 - 64 kbps VBR]",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather MP3-NODE-xpost.mp3 [Discworld Book 20 - 64 kbps VBR]",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather MP3-NODE-xpost.mp3 [Discworld 21 - 64 kbps VBR]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather MP3-NODE-xpost.mp3 [Discworld Book 21 - 64 kbps VBR]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather MP3-NODE-xpost.mp3 [Discworld 20-64kbps VBR]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather MP3-NODE-xpost.mp3 [Discworld 20 - 64 kb/s VBR]",
        false
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather MP3-NODE-xpost.mp3 [Discworld 21 - 64 kb/s VBR]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "Terry Pratchett - Hogfather MP3-NODE-xpost.mp3 [Discworld 20-64kb/s VBR]",
        true
      ],
      [
        Request.create!(book: Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", series_position: "-1", book_type: :audiobook), user: @user, status: :pending, language: "en"),
        "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth -01] [128kbps]",
        false
      ]
    ].each do |request, release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "all ReleaseScorer regexp constants and static literals are linear time" do
    require "prism"

    source = File.read(Rails.root.join("app/services/release_scorer.rb"))
    names = []
    literal_regexes = []
    stack = [ Prism.parse(source).value ]
    while (node = stack.pop)
      if node.is_a?(Prism::ConstantWriteNode)
        names << node.name
      elsif node.is_a?(Prism::RegularExpressionNode)
        flags = 0
        flags |= Regexp::IGNORECASE if node.ignore_case?
        flags |= Regexp::EXTENDED if node.extended?
        flags |= Regexp::MULTILINE if node.multi_line?
        literal_regexes << [ node.location.start_line, Regexp.new(node.unescaped, flags) ]
      end
      stack.concat(node.compact_child_nodes)
    end

    non_linear_consts = names.uniq.select do |name|
      value = ReleaseScorer.const_get(name)
      value.is_a?(Regexp) && !Regexp.linear_time?(value)
    end
    non_linear_literals = literal_regexes.reject { |_, rx| Regexp.linear_time?(rx) }.map(&:first)

    assert_empty non_linear_consts
    assert_empty non_linear_literals
  end

  test "linear author credit stripping matches SequenceMarker.without_author_credit" do
    [
      [ "J. R. R. Tolkien - The Hobbit [Thé Hôbbit] J. R. R. Tolkien", "J. R. R. Tolkien", "The Hobbit" ],
      [ "The Red Book C. G. Jung", "Carl Gustav Jung", "The Red Book" ],
      [ "Book C. G. Jung", "Carl Gustav Jung", "Book C" ],
      [ "Patrick O'Brien - Master and Commander", "Patrick O'Brien", "Master and Commander" ],
      [ "O'J. Tolkien - The Hobbit", "J. R. R. Tolkien", "The Hobbit" ],
      [ "The Hobbit: Vol. I by J. R. R. Tolkien", "J. R. R. Tolkien", "The Hobbit: Book 1" ],
      [ "T. C. Boyle - Water Music", "T. C. Boyle", "Water Music" ],
      [ "Shakespeare's Sonnets - William Shakespeare", "William Shakespeare", "Shakespeare's Sonnets" ],
      [ "J. R. R. Tolkien - J. Tolkien - J. X. Tolkien - The Hobbit", "J. R. R. Tolkien", "The Hobbit" ],
      [ "Vol (2) - The Hobbit English EPUB", "Vol 2", "The Hobbit" ],
      [ "Book (II) - The Hobbit English EPUB", "Vol. 2", "The Hobbit" ],
      [ "Vol2 - The Hobbit English EPUB", "Book 2", "The Hobbit" ],
      [ "The Hobbit T. C. Boyle", "T. C. Boyle", "The Hobbit" ],
      [ "The Hobbit Book (1) - Vol 1", "Vol 1", "The Hobbit Book 1" ]
    ].each do |release_title, author, book_title|
      book = Book.new(title: book_title, author: author, book_type: :ebook)
      req = Request.new(book: book, language: "en")
      scorer = ReleaseScorer.new(SearchResult.new(title: release_title, request: req), req)
      expected = SequenceMarker.without_author_credit(release_title, author: author, protected_title: book_title)
      actual = scorer.send(:strip_author_credit, release_title, author: author, protected_title: book_title)
      assert_equal expected, actual, release_title
    end

    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    vol_book = Book.create!(title: "The Hobbit", author: "Vol 2", book_type: :ebook)
    vol_request = Request.create!(book: vol_book, user: @user, status: :pending, language: "en")
    vol_result = SearchResult.new(title: "Vol (2) - The Hobbit English EPUB", seeders: 25)
    vol_score = ReleaseScorer.score(vol_result, vol_request)
    assert_equal false, ReleaseScorer.extra_title_words?(vol_result, vol_request)
    assert_equal true, vol_score.breakdown[:auto_select_allowed]
  end

  test "resolves qualified paired and conjunction terminal conversion targets for lossless bitrate cap" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    prefix = "J. R. R. Tolkien - The Hobbit English Audiobook "
    suffix = " 640-960kbps VBR.m4a"

    [
      [ "from FLAC -> ALAC -> [M4A]", true ],
      [ "from FLAC -> ALAC -> [M4A VBR]", true ],
      [ "from [FLAC -> MP3] -> [ALAC]", false ],
      [ "from [FLAC -> MP3] -> [ALAC VBR]", false ],
      [ "from [FLAC -> ALAC / MP3]", true ],
      [ "from [FLAC -> ALAC and MP3]", true ],
      [ "[from FLAC -> ALAC and MP3]", true ],
      [ "from [FLAC -> ALAC or MP3]", true ],
      [ "from FLAC -> ALAC and MP3", true ],
      [ "from FLAC -> ALAC -> AAX", true ],
      [ "from FLAC -> ALAC -> [AAX VBR]", true ],
      [ "from FLAC -> ALAC -> [ALAC -> Unknown]", true ],
      [ "from [FLAC -> ALAC -> ?]", true ],
      [ "from FLAC -> [ALAC -> ?]", true ],
      [ "from FLAC to [ALAC -> ?]", true ],
      [ "from FLAC to [MP3 -> ALAC]", false ],
      [ "from FLAC -> [MP3 -> ALAC]", false ],
      [ "from FLAC to [ALAC to ?]", true ],
      [ "from FLAC to [MP3 to ALAC]", false ],
      [ "from FLAC to [MP3 to (ALAC -> ?) VBR]", true ],
      [ "from FLAC to [MP3 to (ALAC => ?) VBR]", true ],
      [ "from FLAC to [MP3 to (ALAC ⇒ ?) VBR]", true ],
      [ "from FLAC to [MP3 to (ALAC -> ?)]", true ],
      [ "from FLAC to [ALAC to (MP3 -> ALAC) VBR]", false ],
      [ "from FLAC to [ALAC to (MP3 => ALAC) VBR]", false ],
      [ "from FLAC to [ALAC to (MP3 ⇒ ALAC) VBR]", false ],
      [ "from FLAC to [ALAC to (MP3 -> ALAC)]", false ],
      [ "from FLAC to [ALAC to (MP3 -> ALAC) MP3]", true ],
      [ "from FLAC to [(MP3 -> ALAC) VBR]", false ],
      [ "from FLAC to [(ALAC -> ?) VBR]", true ],
      [ "from FLAC to [(MP3 -> ALAC) MP3]", true ],
      [ "from FLAC to [((MP3 -> ALAC)) VBR]", false ],
      [ "from FLAC to [((MP3 -> ALAC)) MP3]", true ],
      [ "from FLAC to [((ALAC -> ?)) VBR]", true ],
      [ "from [FLAC to (MP3 -> ALAC) and MP3]", true ],
      [ "from [FLAC to (MP3 -> ALAC) / MP3]", true ],
      [ "from [FLAC to (MP3 -> ALAC) MP3]", true ],
      [ "from [FLAC to (MP3 -> ALAC) VBR]", false ],
      [ "[from FLAC to (MP3 -> ALAC) and MP3]", true ],
      [ "from [FLAC to (ALAC) to (?)]", true ],
      [ "from [FLAC to (ALAC) to ()]", true ],
      [ "from [FLAC to (ALAC) to (Unknown)]", true ],
      [ "from FLAC to (ALAC) to (?)", true ],
      [ "from FLAC to (ALAC) to ()", true ],
      [ "from FLAC to (ALAC) to", true ],
      [ "from FLAC to (ALAC) to (?? (ALAC))", true ],
      [ "from FLAC to (ALAC) to (?? (ALAC)) [ALAC]", false ],
      [ "from FLAC to (ALAC) to [ALAC", true ],
      [ "from FLAC to (ALAC) to [VBR ALAC", true ],
      [ "from FLAC to (ALAC) to [(ALAC)", true ],
      [ "ALAC from M4B to [VBR MP3", true ],
      [ "ALAC (from M4B to [VBR MP3)", true ],
      [ "ALAC [from M4B to (VBR MP3]", true ],
      [ "ALAC from M4B to (VBR MP3 [ALAC)", true ],
      [ "ALAC from M4B to [VBR MP3 (ALAC]", true ],
      [ "ALAC from M4B to (?? (MP3))", true ],
      [ "(from MP3 to VBR [ALAC)", true ],
      [ "ALAC (from M4B to [VBR ALAC])", false ],
      [ "ALAC (from M4B to [VBR MP3])", true ],
      [ "ALAC (from M4B to VBR MP3)", true ],
      [ "ALAC [from M4B to VBR MP3]", true ],
      [ "ALAC from M4B to (VBR MP3) to [ALAC", true ],
      [ "ALAC from M4B to (VBR MP3) to (?? (ALAC))", true ],
      [ "ALAC (from M4B to VBR ALAC)", false ],
      [ "ALAC from M4B to VBR MP3 to (?? (ALAC))", true ],
      [ "ALAC from M4B to VBR 128 kbps MP3 to (?? (ALAC))", true ],
      [ "ALAC from M4B to VBR 128kb/s MP3 to (?? (ALAC))", true ],
      [ "ALAC from M4B to VBR 128 kb/s MP3 to (?? (ALAC))", true ],
      [ "ALAC [from M4B to (VBR MP3) to [ALAC]", true ],
      [ "ALAC (from M4B to (VBR MP3) to (ALAC)", true ],
      [ "ALAC [from M4B to [VBR ALAC]]", false ],
      [ "from [FLAC to (ALAC) to [?]]", true ],
      [ "from [FLAC to (ALAC) to [?]] [ALAC]", false ],
      [ "ALAC to (?)", true ],
      [ "from [FLAC to (MP3) to (ALAC)]", false ],
      [ "ALAC => ?", true ],
      [ "ALAC ⇒ ?", true ],
      [ "FLAC => ALAC", false ],
      [ "ALAC => ? [ALAC]", false ],
      [ "from [FLAC -> ALAC -> ? MP3]", true ],
      [ "from FLAC -> ALAC -> ?", true ],
      [ "from [FLAC -> ALAC -> ?] [ALAC]", false ],
      [ "ALAC -> ?", true ],
      [ "ALAC → ?", true ],
      [ "[ALAC] -> ?", true ],
      [ "ALAC -> M4A", true ],
      [ "FLAC -> ALAC", false ],
      [ "ALAC -> ? [ALAC]", false ],
      [ "from [FLAC -> ALAC MP3]", true ],
      [ "from [FLAC -> ALAC M4B]", true ],
      [ "from FLAC -> [ALAC MP3]", true ],
      [ "from [FLAC -> ALAC VBR]", false ],
      [ "from FLAC -> [ALAC VBR]", false ],
      [ "from [FLAC -> M4A] / [ALAC]", true ],
      [ "from [FLAC] -> [ALAC] | [MP3]", true ],
      [ "from [M4B] | [ALAC]", false ],
      [ "ALAC from [M4B] | [MP3]", true ]
    ].each do |segment, expected_extra|
      title = "#{prefix}#{segment}#{suffix}"
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end
  end

  test "keeps ordinary five- and six-word explicit narrator credits eligible while preserving derivative vetoes" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, narrator: nil)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    [
      [ "J. R. R. Tolkien - The Hobbit [Read by Maria Eduarda Alves Martins Silva] English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Read by John Richard William David Edward Smith] English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit (Read by Maria Eduarda Alves Martins Silva) Abridged English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit [Read by Maria Eduarda Alves Martins Silva Retelling] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit [Read by John Richard William David Edward Smith Extra] English M4B", true ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end
  end

  test "treats ASCII continuation arrows consistently with unicode arrows for series and bare narrator tags" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, book_type: :ebook)
    ebook_request = Request.create!(book: ebook, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien -> [Middle Earth 01] - The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien => [Middle Earth 01] - The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien → [Middle Earth 01] - The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien \u279c [Zombies 01] - The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien ; [Zombies 01] - The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien - [Middle Earth 01] - The Hobbit English EPUB", false ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25, provider_payload: { "series" => "Middle Earth" })
      score = ReleaseScorer.score(result, ebook_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, ebook_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end

    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Andy Serkis", book_type: :audiobook)
    audio_request = Request.create!(book: audiobook, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit -> [Peter Pan] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit => [Peter Pan] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit → [Peter Pan] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit \u279c [Vampire Hunters] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit ; [Vampire Hunters] English M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit - [Andy Serkis] English M4B", false ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, audio_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, audio_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end
  end

  test "carries confirmed codec context across standalone file tags and complete ratios while preserving resets" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")

    [
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [128] [1 file]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1/1] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [128] [1/1]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 track] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [12 tracks] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [Unabridged] [1 file] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] [2024] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [2024] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [2024] [2 CDs] [128]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] / [2024] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] [2024] / [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] | [2024] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [2024] / [128] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [2024] \u279c [128] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [2024] [128] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 | [1 file] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] | [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 | [1/1] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1/1] | [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] / [128] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1/1] / [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 / [1 file] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 \u2215 [1 file] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] \u2215 [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1/1] \u2215 [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] / 128", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1/1] / 128", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file / 128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] / [Unabridged] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] / English 128", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 disc] / [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [128] [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [128] [1 file] [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1/1] [128] [64]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1/1] [02]", true ],
      [ "J. R. R. Tolkien - The Hobbit English MP3 [1 file -> 128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [1 file] [128]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [1/1] [128]", true ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end

    codec_titled_book = Book.create!(title: "Learning MP3", author: "Jane Doe", book_type: :audiobook)
    codec_titled_request = Request.create!(book: codec_titled_book, user: @user, status: :pending, language: "en")
    [
      "Jane Doe - Learning MP3 English Audiobook [1 file] [128]",
      "Jane Doe - Learning MP3 English Audiobook [1/1] [128]"
    ].each do |title|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, codec_titled_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, codec_titled_request), title
      assert_equal false, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end
  end

  test "recognizes matching recorded series positions across validated metadata-only gaps" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    fellowship = Book.create!(
      title: "The Fellowship of the Ring",
      author: "J. R. R. Tolkien",
      series: "The Lord of the Rings",
      series_position: "1",
      book_type: :audiobook
    )
    fellowship_request = Request.create!(book: fellowship, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [English] [Book 1] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [English] [Unabridged] [Book 1] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book I] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 128] [Book 1] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [128 MP3] [Book 1] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3] [128] [Book 1] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] MP3 128 [Book 1] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] 128 MP3 [Book 1] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 128kbps] [Book 1] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [MP3 128] [Book 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [128 MP3] [Book 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [MP3] [128] [Book 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [Unabridged] [Book 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] 128 MP3 [Book 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] MP3 128 [Book 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings].MP3.128.[Book 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] \u0661\u0662\u0668 MP3 [Book 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings 1 and 8.5 hrs] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings 1 and 128 MP3] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings 1,0] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings 1.0] M4B", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [1] MP3 [1 file] [128]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [1] MP3 [1/1] [128]", false ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings 1 \u00e0 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings 1 \u279c 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [Unabridged] [; 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [Unabridged] [\u279c 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings 1, 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings 1, 0] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings 1 and 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings 1 - 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] ; retail [Book 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B [The Lord of the Rings] [Unabridged] ; [Book 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] 128 [Book 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1-1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1 and 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1 / 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1, 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Tome 1 \u00e0 1] M4B [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 128] [Tome 1 \u00e0 1] M4B [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Tome 1 a 1] M4B [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Book 1 en 1] M4B [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [and] [Book 1] M4B [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3; 128] [Book 1] M4B [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [and] [Book 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [MP3; 128] [Book 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [Unabridged] + [Book 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] 128 [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings 128] MP3 [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Book 1-1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Book 1 and 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Book 1 / 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 128] [64] [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 128] [MP3 64] [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 128] [Book 1] [MP3 64] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [128] [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 | 128] [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 / 128] [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 02] [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 128] [Book 2] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 2] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1-2] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1.5] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] + [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] | [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] + [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] and [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Bonus] [Book 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [CD 1] M4B", true ],
      [ "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Book 1] [Part 1] M4B", true ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, fellowship_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, fellowship_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end

    two_towers = Book.create!(
      title: "The Two Towers",
      author: "J. R. R. Tolkien",
      series: "The Lord of the Rings",
      series_position: "2",
      book_type: :audiobook
    )
    two_towers_request = Request.create!(book: two_towers, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Two Towers English [The Lord of the Rings] [Unabridged] [Book 2] M4B", false ],
      [ "J. R. R. Tolkien - The Two Towers English [The Lord of the Rings] [Unabridged] [Book 1] M4B", true ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, two_towers_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, two_towers_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end

    return_king = Book.create!(
      title: "The Return of the King",
      author: "J. R. R. Tolkien",
      series: "The Lord of the Rings",
      series_position: "3",
      book_type: :audiobook
    )
    return_king_request = Request.create!(book: return_king, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Return of the King English [The Lord of the Rings] [Unabridged] [Book 3] M4B", false ],
      [ "J. R. R. Tolkien - The Return of the King English [The Lord of the Rings] [Unabridged] [Book 2] M4B", true ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, return_king_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, return_king_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end
  end

  test "rejects condensation, discussion questions, and easy reader derivatives across series, narrator, and scene-group recognizers" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, book_type: :ebook)
    ebook_request = Request.create!(book: ebook, user: @user, status: :pending, language: "en")
    [
      "J. R. R. Tolkien - The Hobbit [Condensation 01] English EPUB",
      "J. R. R. Tolkien - The Hobbit [Stage Reading 01] English EPUB",
      "J. R. R. Tolkien - The Hobbit [abridgedreading 01] English EPUB",
      "J. R. R. Tolkien - The Hobbit English EPUB-Condensation-xpost.epub [retail]"
    ].each do |title|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, ebook_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, ebook_request), title
      assert_equal false, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end

    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, narrator: nil, book_type: :audiobook)
    audio_request = Request.create!(book: audiobook, user: @user, status: :pending, language: "en")
    [
      "J. R. R. Tolkien - The Hobbit [Discussion Questions] English M4B",
      "J. R. R. Tolkien - The Hobbit [Easy Reader] English M4B",
      "J. R. R. Tolkien - The Hobbit [Stage Reading] English M4B",
      "J. R. R. Tolkien - The Hobbit English M4B-ShortenedText-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-SimplifiedText-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-abridgedreading-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-ABRIDGEDREADING-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-shortenedreading-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-EasyReader-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-DiscussionQuestions-xpost.m4b [retail]"
    ].each do |title|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, audio_request)
      assert_equal true, ReleaseScorer.extra_title_words?(result, audio_request), title
      assert_equal false, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end
  end

  test "rejects checksum-hidden forbidden series separators, long-gap position lists, metadata-like scene groups, companion maps, alternate finales, mixed-case bare narrators, and over-cap author illustrator credits" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    series_audio = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Middle Earth",
      series_position: "1",
      book_type: :audiobook
    )
    series_audio_request = Request.create!(book: series_audio, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth] [Unabridged] [; 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth 1] [/ 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth] [Unabridged] [; Book 1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth 1 ;] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth 1] / [1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 1 and#{' ' * 49}1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 1 -#{' ' * 49}1] [deadbeef]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth] [Unabridged] [Book 1] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 1 and#{' ' * 49}8.5 hrs] [deadbeef]", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 1 and#{' ' * 49}128 MP3] [deadbeef]", false ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, series_audio_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, series_audio_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end

    ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, book_type: :ebook)
    ebook_request = Request.create!(book: ebook, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit English EPUB-ILLUSTRATED (retail)", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-PROPER (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-RETAIL (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERED-xpost.epub [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB.CHAPTERED.epub [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB_CHAPTERED.epub [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB CHAPTERED.epub [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERED", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Printable Maps 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Middle Earth Maps 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [middleearthmaps 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English EPUB-middleearthmaps-xpost.epub [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Answer Key 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Solution Manual 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Reading Questions 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Supplemental Material 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Reading Exercises 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Classroom Activities 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Vocabulary Builder 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Teacher Training 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Missing Pages 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Visual Novel 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Role-Playing Game 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Role Playing Game 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Roleplay Game 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Party Game 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Computer Game 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Console Game 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Mobile Games 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Point and Click Games 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Tower Defense Games 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Matching Tiles 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [DLC 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Core Rules 01] PDF", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Campaign Module 01] PDF", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Atlas of Middle Earth 01] PDF", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Making Of 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Miniatures 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Dungeon Crawl 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Learning Cards 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Action Figures 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Quickstart 01] PDF", true ],
      [ "J. R. R. Tolkien - The Hobbit English [CDs 1-9 of 9] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [128-192kbps] [Retail] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [OVA 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Memory Match 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Word Search 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Crossword Puzzles 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Escape Room 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Tarot Deck 01] EPUB", true ],
      [ "J. R. R. Tolkien - [The Hunger Games 01] - The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Instructor's Manual 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Instructor’s Manual 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Instructor\u02BCs Manual 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Teacher's Guide 01] EPUB", true ],
      [ "J. R. R. Tolkien - [Middle Earth 01] - The Hobbit English EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Middle Earth 01] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Illustrated by Alan Lee and J. R. R. Tolkien, Retail] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Illustrated by Alan Lee, Retail] EPUB", false ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, ebook_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, ebook_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end

    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, narrator: nil, book_type: :audiobook)
    audio_request = Request.create!(book: audiobook, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED-xpost.m4b [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B_CHAPTERED-xpost.m4b [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B.CHAPTERED-xpost.m4b [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B CHAPTERED-xpost.m4b [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit [English] M4B [CHAPTERED]-xpost.m4b [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED 64kbps", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED (retail)", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Alternate Finale] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Alternative Finale] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [alternatefinale] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-alternatefinale-xpost.m4b [retail]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Answer Key]", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B [Solution Manual]", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Reading Questions] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Supplemental Material] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Reading Exercises] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Classroom Activities] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Vocabulary Builder] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Teacher Training] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Listening Practice] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Role-Playing Game] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Role Playing Game] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Roleplay Game] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Word Search] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Party Game] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Memory Match] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Computer Game] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Reading Group] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Character Profiles] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Character Dossier] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Reader Response] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Key Takeaways] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Thematic Exploration] M4B", true ],
      [ "[English] J. R. R. Tolkien - The Hobbit [Scholarly Article] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Midterm Exam] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Debate Brief] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [R\u00E9sum\u00E9 D\u00E9taill\u00E9] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Comentario Literario] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [\u041E\u0431\u0437\u043E\u0440 \u041A\u043D\u0438\u0433\u0438] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [\u0410\u043D\u0430\u043B\u0438\u0437 \u041A\u043D\u0438\u0433\u0438] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Literarische Besprechung] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [#64\u2013128kbps] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [128~192kbps] [Retail] EPUB", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Trivia Night] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Coloring Pages] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Read by Tori Spelling] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Read by Orson Card] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Read by Helen Hunt] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [JOhn SMith] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [JohN SmitH] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [John vAn Smith] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [John McDONALD] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [John O'BRIEN] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED.zip", false ],
      [ "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED [ABCDEF12]", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Ian McDonald] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1-9 of 9] MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] (Discs 1-9 of 9) MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1 to 9 of 9] MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1-9/9] MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [1-9 of 9 CDs] MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] CDs 1-9 of 9 MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1-9 of 9] [9 CDs] MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1-9 of 9] [8 CDs] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 2-9 of 9] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs \u22121\u20139 of 9] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] CDs \u22121\u20139 of 9 MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs -1-9 of 9] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs:-1-9 of 9] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1\u20139 of \u22129] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1\u20139 of -9] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1\u20139 of \u20119] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1\u20139 of \u20109] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs-1-9 of 9] MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1-8 of 9] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1-9 of 10] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [1-9 of 9] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1-9 of 9] [Disc 2] MP3", true ],
      [ "J. R. R. Tolkien - The Hobbit English [128-192kbps] [Retail] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [128~192kbps] [Retail] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [128\u2013192kbps] [Retail] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [128-192kbps].m4b", false ],
      [ "[English] J. R. R. Tolkien - The Hobbit [128\u2013192kbps].m4b", false ],
      [ "[English] J. R. R. Tolkien - The Hobbit [128-192kbps].m4b", false ],
      [ "[English] J. R. R. Tolkien - The Hobbit [128~192kbps].m4b", false ],
      [ "J. R. R. Tolkien - The Hobbit English [64-128kbps] [Retail] MP3", false ],
      [ "J. R. R. Tolkien - The Hobbit English 128-192kbps [Retail] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [192-128kbps] [Retail] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [2-4kbps] [Retail] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Richard O’Brien] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [John van Smith] M4B", true ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, audio_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, audio_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end

    [
      [ "Ian McDonald", "J. R. R. Tolkien - The Hobbit English [Ian McDonald] M4B" ],
      [ "Richard O’Brien", "J. R. R. Tolkien - The Hobbit English [Richard O’Brien] M4B" ],
      [ "John van Smith", "J. R. R. Tolkien - The Hobbit English [John van Smith] M4B" ]
    ].each do |narrator_name, title|
      narrator_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, narrator: narrator_name, book_type: :audiobook)
      narrator_request = Request.create!(book: narrator_book, user: @user, status: :pending, language: "en")
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, narrator_request)
      assert_equal false, ReleaseScorer.extra_title_words?(result, narrator_request), title
      assert_equal true, score.breakdown[:auto_select_allowed], title
    end

    [
      "J. R. R. Tolkien - The Hobbit Book 64 - 128kbps M4B",
      "J. R. R. Tolkien - The Hobbit Book 64-128kbps M4B",
      "J. R. R. Tolkien - The Hobbit Book 64\u2013128kbps M4B",
      "J. R. R. Tolkien - The Hobbit Book 64~128kbps M4B",
      "J. R. R. Tolkien - The Hobbit Book 64 -128kbps M4B",
      "J. R. R. Tolkien - The Hobbit English Book_64-128kbps M4B",
      "J. R. R. Tolkien - The Hobbit English Teil 64\u2013128kbps M4B",
      "J. R. R. Tolkien - The Hobbit English Partie.64-128kbps M4B",
      "J. R. R. Tolkien - The Hobbit English T.64-128kbps M4B"
    ].each do |title|
      book_num_bitrate = SearchResult.new(title: title, seeders: 25)
      book_num_bitrate_score = ReleaseScorer.score(book_num_bitrate, audio_request)
      assert_equal 0, book_num_bitrate_score.breakdown[:title], title
      assert_equal false, book_num_bitrate_score.breakdown[:auto_select_allowed], title
    end

    red_book = Book.create!(title: "The Red Book", author: "Carl Gustav Jung", book_type: :audiobook)
    red_book_request = Request.create!(book: red_book, user: @user, status: :pending, language: "en")
    [
      "Carl Gustav Jung - The Red Book 64\u2013128kbps English M4B",
      "Carl Gustav Jung - The Red Book 64 - 128 kbps English M4B"
    ].each do |title|
      red_book_bitrate = SearchResult.new(title: title, seeders: 25)
      red_book_score = ReleaseScorer.score(red_book_bitrate, red_book_request)
      assert_equal 100, red_book_score.breakdown[:title], title
      assert_equal false, ReleaseScorer.extra_title_words?(red_book_bitrate, red_book_request), title
      assert_equal true, red_book_score.breakdown[:auto_select_allowed], title
    end

    leading_codec_range = SearchResult.new(
      title: "MP3 to FLAC J. R. R. Tolkien - The Hobbit English [640\u2013900kbps]",
      seeders: 25
    )
    leading_codec_score = ReleaseScorer.score(leading_codec_range, audio_request)
    assert_equal false, ReleaseScorer.extra_title_words?(leading_codec_range, audio_request)
    assert_equal true, leading_codec_score.breakdown[:auto_select_allowed]

    unicode_codec_window = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English [Illustrated by #{"Agust\u00EDn de la Pe\u00F1a " * 12}] MP3 to FLAC [640\u2013900kbps]",
      seeders: 25
    )
    assert_nothing_raised { ReleaseScorer.score(unicode_codec_window, audio_request) }

    scorer = ReleaseScorer.new(SearchResult.new(title: "The Hobbit", seeders: 25), audio_request)
    [
      [ "The Hobbit", "The Hobbit 2 English EPUB" ],
      [ "The Hobbit", "The Hobbit2 English EPUB" ],
      [ "The Hobbit", "The Hobbit English 2 EPUB" ],
      [ "The Hobbit", "The Hobbit English 128 MP3" ],
      [ "The Hobbit", "The Hobbit 128 kbps English EPUB" ],
      [ "The Hobbit", "The Hobbit 128 kbps 2 English EPUB" ],
      [ "The Hobbit", "The Hobbit (2024) English EPUB" ],
      [ "The Hobbit", "The Hobbit Book 2 English EPUB" ],
      [ "The Hobbit Book 1", "The Hobbit Book 1 English EPUB" ],
      [ "The Hobbit Book 1", "The Hobbit Book 2 English EPUB" ],
      [ "The Hobbit 1", "The Hobbit 2" ],
      [ "The Hobbit I", "The Hobbit II" ],
      [ "The Hobbit", "The Hobbit 第2巻" ],
      [ "The Hobbit", "The Hobbit 第 2" ],
      [ "The Hobbit", "The Hobbit English M4B" ],
      [ "It", "The Institute It 2" ],
      [ "It", "It 2 English" ],
      [ "book 2024", "book (2024) 2" ],
      [ "The Hobbit 1776", "The Hobbit 1776 2" ],
      [ "The Hobbit", "The Hobbit #{"m" * 2000} English" ],
      [ "#{"word " * 200}end", "#{"word " * 400}end 2" ]
    ].each do |book_title, release_title|
      assert_equal(
        SequenceMarker.sequel_conflict?(book_title, release_title),
        scorer.send(:linear_sequel_conflict?, book_title, release_title),
        "#{book_title.inspect} vs #{release_title.inspect}"
      )
    end

    long_codecs = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English #{"MP3 FLAC M4B " * 3000}[128-192kbps]",
      seeders: 25
    )
    assert_nothing_raised { ReleaseScorer.score(long_codecs, audio_request) }

    repeated_title = "The Hobbit " * 2000
    assert_equal false, scorer.send(:linear_sequel_conflict?, "The Hobbit", "#{repeated_title}English M4B")
    assert_equal true, scorer.send(:linear_sequel_conflict?, "The Hobbit", "#{"The Hobbit 2 " * 2000}English M4B")

    starborn = Book.create!(title: "Starborn", author: "John Martin Smith", series: nil, book_type: :ebook)
    starborn_request = Request.create!(book: starborn, user: @user, status: :pending, language: "en")
    [
      [ "John Martin Smith - Starborn English [Illustrated by Alan Lee and John Martin Smith, Retail] EPUB", true ],
      [ "John Martin Smith - Starborn English [Illustrated by Alan Lee, John Martin Smith, Retail] EPUB", true ],
      [ "John Martin Smith - Starborn English [Illustrated by Alan Lee, John Martin Smith (Retail)] EPUB", true ],
      [ "John Martin Smith - Starborn English Illustrated by Alan Lee, John Martin Smith (Retail) EPUB", true ],
      [ "John Martin Smith - Starborn English Illustrated by Alan Lee, John Martin Smith EPUB", true ],
      [ "John Martin Smith - Starborn English Illustrated by Alan Lee, John#{' ' * 100}Martin Smith EPUB", true ],
      [ "John Martin Smith - Starborn [English] [Illustrated by Alan Lee, John.Martin.Smith] EPUB", true ],
      [ "John Martin Smith - Starborn [English] [Illustrated by Alan Lee, John_Martin_Smith] EPUB", true ],
      [ "John Martin Smith - Starborn English [Illustrated by Alan Lee, John Martin Smith EPUB]", true ],
      [ "John Martin Smith - Starborn English [Illustrated by Alan Lee (John Martin Smith)] EPUB", true ],
      [ "John Martin Smith - Starborn English [Illustrated by John Martin Smith] EPUB", true ],
      [ "John Martin Smith - Starborn English Illustrated by John Martin Smith EPUB", true ],
      [ "John Martin Smith - Starborn English [Illustrated by John Martin Jones] EPUB", true ],
      [ "John Martin Smith - Starborn English [Illustrated by Alan Lee (Retail)] EPUB", false ],
      [ "John Martin Smith - Starborn English [Illustrated by Alan Lee (1st Edition)] EPUB", false ],
      [ "John Martin Smith - Starborn English [Illustrated by Alan Lee (Collector's Edition)] EPUB", false ],
      [ "John Martin Smith - Starborn English [Illustrated by Agustín de la Peña (Retail)] EPUB", false ]
    ].each do |title, expected_extra|
      result = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(result, starborn_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, starborn_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{title} #{score.breakdown.inspect}"
    end

    usenet_chaptered = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED [retail]",
      download_url: "http://example.com/hobbit.nzb",
      seeders: nil
    )
    usenet_chaptered_score = ReleaseScorer.score(usenet_chaptered, audio_request)
    assert_equal true, ReleaseScorer.extra_title_words?(usenet_chaptered, audio_request)
    assert_equal false, usenet_chaptered_score.breakdown[:auto_select_allowed]

    usenet_one_file = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [1 File]",
      download_url: "http://example.com/hobbit-one-file.nzb",
      seeders: nil
    )
    usenet_one_file_score = ReleaseScorer.score(usenet_one_file, audio_request)
    assert_equal false, ReleaseScorer.extra_title_words?(usenet_one_file, audio_request)
    assert_equal true, usenet_one_file_score.breakdown[:auto_select_allowed]

    repeated_possessive = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English [Instructor#{"'s" * 2000} Manual 01] EPUB",
      seeders: 25
    )
    assert_equal true, ReleaseScorer.extra_title_words?(repeated_possessive, ebook_request)

    custom_direct_chaptered = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED",
      source: SearchResult::SOURCE_CUSTOM,
      download_url: "http://example.com/hobbit.m4b",
      provider_payload: { "download_type" => "direct" },
      seeders: nil
    )
    custom_direct_score = ReleaseScorer.score(custom_direct_chaptered, audio_request)
    assert_equal false, ReleaseScorer.extra_title_words?(custom_direct_chaptered, audio_request)
    assert_equal true, custom_direct_score.breakdown[:auto_select_allowed]

    custom_usenet_chaptered = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED",
      source: SearchResult::SOURCE_CUSTOM,
      download_url: nil,
      provider_payload: { "download_type" => "usenet" },
      seeders: nil
    )
    custom_usenet_score = ReleaseScorer.score(custom_usenet_chaptered, audio_request)
    assert_equal true, ReleaseScorer.extra_title_words?(custom_usenet_chaptered, audio_request)
    assert_equal false, custom_usenet_score.breakdown[:auto_select_allowed]

    chaptered_author_book = Book.create!(title: "The Hobbit", author: "John Chaptered", book_type: :audiobook)
    chaptered_author_request = Request.create!(book: chaptered_author_book, user: @user, status: :pending, language: "en")
    chaptered_author_nzb = SearchResult.new(
      title: "The Hobbit - John Chaptered English M4B",
      download_url: "http://example.com/hobbit-author.nzb",
      seeders: nil
    )
    chaptered_author_score = ReleaseScorer.score(chaptered_author_nzb, chaptered_author_request)
    assert_equal false, ReleaseScorer.extra_title_words?(chaptered_author_nzb, chaptered_author_request)
    assert_equal true, chaptered_author_score.breakdown[:auto_select_allowed]

    abbrev_chaptered_author_nzb = SearchResult.new(
      title: "The Hobbit - J. Chaptered English M4B",
      download_url: "http://example.com/hobbit-j-author.nzb",
      seeders: nil
    )
    abbrev_chaptered_author_score = ReleaseScorer.score(abbrev_chaptered_author_nzb, chaptered_author_request)
    assert_equal false, ReleaseScorer.extra_title_words?(abbrev_chaptered_author_nzb, chaptered_author_request)
    assert_equal true, abbrev_chaptered_author_score.breakdown[:auto_select_allowed]

    reversed_chaptered_author_nzb = SearchResult.new(
      title: "Chaptered, John - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-rev-author.nzb",
      seeders: nil
    )
    reversed_chaptered_author_score = ReleaseScorer.score(reversed_chaptered_author_nzb, chaptered_author_request)
    assert_equal false, ReleaseScorer.extra_title_words?(reversed_chaptered_author_nzb, chaptered_author_request)
    assert_equal true, reversed_chaptered_author_score.breakdown[:auto_select_allowed]

    cross_bracket_author_nzb = SearchResult.new(
      title: "[CHAPTERED] John - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-cross-author.nzb",
      seeders: nil
    )
    cross_bracket_author_score = ReleaseScorer.score(cross_bracket_author_nzb, chaptered_author_request)
    assert_equal true, ReleaseScorer.extra_title_words?(cross_bracket_author_nzb, chaptered_author_request)
    assert_equal false, cross_bracket_author_score.breakdown[:auto_select_allowed]

    forward_bracket_author_nzb = SearchResult.new(
      title: "John [CHAPTERED] - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-forward-bracket-author.nzb",
      seeders: nil
    )
    forward_bracket_author_score = ReleaseScorer.score(forward_bracket_author_nzb, chaptered_author_request)
    assert_equal true, ReleaseScorer.extra_title_words?(forward_bracket_author_nzb, chaptered_author_request)
    assert_equal false, forward_bracket_author_score.breakdown[:auto_select_allowed]

    middle_initial_author_nzb = SearchResult.new(
      title: "J. R. Chaptered - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-jr-author.nzb",
      seeders: nil
    )
    middle_initial_author_score = ReleaseScorer.score(middle_initial_author_nzb, chaptered_author_request)
    assert_equal false, ReleaseScorer.extra_title_words?(middle_initial_author_nzb, chaptered_author_request)
    assert_equal true, middle_initial_author_score.breakdown[:auto_select_allowed]

    unrelated_paren_series_book = Book.create!(
      title: "The Hobbit",
      author: "John Chaptered",
      series: "The Legend (Saga)",
      series_position: "1",
      book_type: :audiobook
    )
    unrelated_paren_series_request = Request.create!(book: unrelated_paren_series_book, user: @user, status: :pending, language: "en")
    unrelated_paren_nzb = SearchResult.new(
      title: "John [CHAPTERED] - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-unrelated-paren.nzb",
      seeders: nil
    )
    unrelated_paren_score = ReleaseScorer.score(unrelated_paren_nzb, unrelated_paren_series_request)
    assert_equal true, ReleaseScorer.extra_title_words?(unrelated_paren_nzb, unrelated_paren_series_request)
    assert_equal false, unrelated_paren_score.breakdown[:auto_select_allowed]

    mismatched_paren_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Tales Chaptered (Saga)",
      series_position: "1",
      book_type: :audiobook
    )
    mismatched_paren_series_request = Request.create!(book: mismatched_paren_series_book, user: @user, status: :pending, language: "en")
    mismatched_paren_nzb = SearchResult.new(
      title: "[Tales [CHAPTERED] Saga 01] J. R. R. Tolkien - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-mismatched-paren.nzb",
      seeders: nil
    )
    mismatched_paren_score = ReleaseScorer.score(mismatched_paren_nzb, mismatched_paren_series_request)
    assert_equal true, ReleaseScorer.extra_title_words?(mismatched_paren_nzb, mismatched_paren_series_request)
    assert_equal false, mismatched_paren_score.breakdown[:auto_select_allowed]

    spaced_paren_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Tales ( Chaptered )",
      series_position: "1",
      book_type: :audiobook
    )
    spaced_paren_series_request = Request.create!(book: spaced_paren_series_book, user: @user, status: :pending, language: "en")
    spaced_paren_nzb = SearchResult.new(
      title: "[Tales ( Chaptered ) 01] J. R. R. Tolkien - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-spaced-paren.nzb",
      seeders: nil
    )
    spaced_paren_score = ReleaseScorer.score(spaced_paren_nzb, spaced_paren_series_request)
    assert_equal false, ReleaseScorer.extra_title_words?(spaced_paren_nzb, spaced_paren_series_request)
    assert_equal true, spaced_paren_score.breakdown[:auto_select_allowed]

    paren_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Tales (Chaptered)",
      series_position: "1",
      book_type: :audiobook
    )
    paren_series_request = Request.create!(book: paren_series_book, user: @user, status: :pending, language: "en")
    paren_series_nzb = SearchResult.new(
      title: "[Tales (Chaptered) 01] J. R. R. Tolkien - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-paren-series.nzb",
      seeders: nil
    )
    paren_series_score = ReleaseScorer.score(paren_series_nzb, paren_series_request)
    assert_equal false, ReleaseScorer.extra_title_words?(paren_series_nzb, paren_series_request)
    assert_equal true, paren_series_score.breakdown[:auto_select_allowed]

    accented_paren_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Éclectique (Chaptered)",
      series_position: "1",
      book_type: :audiobook
    )
    accented_paren_series_request = Request.create!(book: accented_paren_series_book, user: @user, status: :pending, language: "en")
    [
      [ "[Eclectique (Chaptered) 01] J. R. R. Tolkien - The Hobbit English M4B", false ],
      [ "[Eclectique \uFF08Chaptered\uFF09 01] J. R. R. Tolkien - The Hobbit English M4B", false ]
    ].each do |title, expected_extra|
      accented_nzb = SearchResult.new(
        title: title,
        download_url: "http://example.com/hobbit-accented-paren-series.nzb",
        seeders: nil
      )
      accented_score = ReleaseScorer.score(accented_nzb, accented_paren_series_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(accented_nzb, accented_paren_series_request), title
      assert_equal !expected_extra, accented_score.breakdown[:auto_select_allowed], title
    end

    fullwidth_paren_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Éclectique \uFF08Chaptered\uFF09",
      series_position: "1",
      book_type: :audiobook
    )
    fullwidth_paren_series_request = Request.create!(book: fullwidth_paren_series_book, user: @user, status: :pending, language: "en")
    [
      [ "[Eclectique (Chaptered) 01] J. R. R. Tolkien - The Hobbit English M4B", false ],
      [ "[Eclectique \uFF08Chaptered\uFF09 01] J. R. R. Tolkien - The Hobbit English M4B", false ]
    ].each do |title, expected_extra|
      fullwidth_nzb = SearchResult.new(
        title: title,
        download_url: "http://example.com/hobbit-fullwidth-paren-series.nzb",
        seeders: nil
      )
      fullwidth_score = ReleaseScorer.score(fullwidth_nzb, fullwidth_paren_series_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(fullwidth_nzb, fullwidth_paren_series_request), title
      assert_equal !expected_extra, fullwidth_score.breakdown[:auto_select_allowed], title
    end

    fullwidth_bracket_author_nzb = SearchResult.new(
      title: "John \uFF3BCHAPTERED\uFF3D - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-fullwidth-bracket-author.nzb",
      seeders: nil
    )
    fullwidth_bracket_author_score = ReleaseScorer.score(fullwidth_bracket_author_nzb, chaptered_author_request)
    assert_equal true, ReleaseScorer.extra_title_words?(fullwidth_bracket_author_nzb, chaptered_author_request)
    assert_equal false, fullwidth_bracket_author_score.breakdown[:auto_select_allowed]

    article_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "The Chaptered Tales",
      series_position: "1",
      book_type: :audiobook
    )
    article_series_request = Request.create!(book: article_series_book, user: @user, status: :pending, language: "en")
    [
      [ "[Chaptered Tales 01] J. R. R. Tolkien - The Hobbit English M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Chaptered Tales 01] M4B", false ],
      [ "[CHAPTERED] Tales 01 J. R. R. Tolkien - The Hobbit English M4B", true ]
    ].each do |title, expected_extra|
      article_series_nzb = SearchResult.new(
        title: title,
        download_url: "http://example.com/hobbit-article-series.nzb",
        seeders: nil
      )
      article_series_score = ReleaseScorer.score(article_series_nzb, article_series_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(article_series_nzb, article_series_request), title
      assert_equal !expected_extra, article_series_score.breakdown[:auto_select_allowed], title
    end

    leading_usenet_chaptered = SearchResult.new(
      title: "[CHAPTERED] J. R. R. Tolkien - The Hobbit English M4B",
      download_url: "http://example.com/hobbit-leading-chaptered.nzb",
      seeders: nil
    )
    leading_usenet_chaptered_score = ReleaseScorer.score(leading_usenet_chaptered, audio_request)
    assert_equal true, ReleaseScorer.extra_title_words?(leading_usenet_chaptered, audio_request)
    assert_equal false, leading_usenet_chaptered_score.breakdown[:auto_select_allowed]

    chaptered_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Chaptered Tales",
      series_position: "1",
      book_type: :audiobook
    )
    chaptered_series_request = Request.create!(book: chaptered_series_book, user: @user, status: :pending, language: "en")
    chaptered_series_nzb = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English [Chaptered Tales 01] M4B",
      download_url: "http://example.com/hobbit-series.nzb",
      seeders: nil
    )
    chaptered_series_score = ReleaseScorer.score(chaptered_series_nzb, chaptered_series_request)
    assert_equal false, ReleaseScorer.extra_title_words?(chaptered_series_nzb, chaptered_series_request)
    assert_equal true, chaptered_series_score.breakdown[:auto_select_allowed]
  end

  test "rejects localized literary criticism bare tags and abridged hash-prefixed bitrate ranges while preserving valid controls" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    hobbit_audio = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    hobbit_request = Request.create!(book: hobbit_audio, user: @user, status: :pending, language: "en")

    [
      [ "J. R. R. Tolkien - The Hobbit English [Книжное Обозрение] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Литературное Обозрение] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Literaturkritik Kompakt] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Werkanalyse Kompakt] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Boekbespreking Compleet] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [Владимир Левашёв] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [David Nathan] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [#64–128kbps] [Abridged] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [64–128kbps] [Abridged] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Abridged] M4B", false ]
    ].each do |title, expected_extra|
      candidate = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(candidate, hobbit_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(candidate, hobbit_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], title
    end

    de_audio_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "David Nathan", book_type: :audiobook)
    de_audio_request = Request.create!(book: de_audio_book, user: @user, status: :pending, language: "de")
    [
      [ "J. R. R. Tolkien - The Hobbit German [Kompaktfassung Deutsch] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit German [Hörspielfassung Komplett] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit German [David Nathan] M4B", false ]
    ].each do |title, expected_extra|
      candidate = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(candidate, de_audio_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(candidate, de_audio_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], title
    end

    ru_audio_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Владимир Левашёв", book_type: :audiobook)
    ru_audio_request = Request.create!(book: ru_audio_book, user: @user, status: :pending, language: "ru")
    [
      [ "J. R. R. Tolkien - The Hobbit Russian [Звуковая Инсценировка] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit Russian [Радиопостановка Полная] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit Russian [Владимир Левашёв] M4B", false ]
    ].each do |title, expected_extra|
      candidate = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(candidate, ru_audio_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(candidate, ru_audio_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], title
    end

    payload_corroborated = SearchResult.new(
      title: "[1/3] - \"J. R. R. Tolkien - The Hobbit (1937) [Andy Serkis] [Chaptered].mp3\"",
      provider_payload: { "narrator" => "Andy Serkis" },
      seeders: 25
    )
    payload_score = ReleaseScorer.score(payload_corroborated, hobbit_request)
    assert_equal false, ReleaseScorer.extra_title_words?(payload_corroborated, hobbit_request)
    assert_equal true, payload_score.breakdown[:auto_select_allowed]

    hg_audio = Book.create!(title: "The Hunger Games", author: "Suzanne Collins", series: "The Hunger Games", series_position: "1", book_type: :audiobook)
    hg_audio_request = Request.create!(book: hg_audio, user: @user, status: :pending, language: "en")
    cf_audio = SearchResult.new(title: "Suzanne Collins - The Hunger Games English [Catching Fire] M4B", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(cf_audio, hg_audio_request)
    assert_equal false, ReleaseScorer.score(cf_audio, hg_audio_request).breakdown[:auto_select_allowed]

    twilight = Book.create!(title: "Twilight", author: "Stephenie Meyer", book_type: :audiobook)
    twilight_request = Request.create!(book: twilight, user: @user, status: :pending, language: "en")
    ms_audio = SearchResult.new(title: "Stephenie Meyer - Twilight English [Midnight Sun] M4B", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(ms_audio, twilight_request)
    assert_equal false, ReleaseScorer.score(ms_audio, twilight_request).breakdown[:auto_select_allowed]

    scarlet_cz = Book.create!(title: "Šarlatové písmeno", author: "Nathaniel Hawthorne", book_type: :audiobook)
    scarlet_cz_request = Request.create!(book: scarlet_cz, user: @user, status: :pending, language: "cs")
    cz_drama = SearchResult.new(title: "Nathaniel Hawthorne - Šarlatové písmeno Czech [Dramatizovaná Četba] M4B", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(cz_drama, scarlet_cz_request)
    assert_equal false, ReleaseScorer.score(cz_drama, scarlet_cz_request).breakdown[:auto_select_allowed]

    hg_ebook = Book.create!(title: "The Hunger Games", author: "Suzanne Collins", series: nil, book_type: :ebook)
    hg_ebook_request = Request.create!(book: hg_ebook, user: @user, status: :pending, language: "en")
    [
      "Suzanne Collins - The Hunger Games English [Catching Fire 02] EPUB",
      "Suzanne Collins - [Catching Fire 02] - The Hunger Games English EPUB"
    ].each do |title|
      cf_ebook = SearchResult.new(title: title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(cf_ebook, hg_ebook_request), title
      assert_equal false, ReleaseScorer.score(cf_ebook, hg_ebook_request).breakdown[:auto_select_allowed], title
    end

    hg_audio_blank = Book.create!(title: "The Hunger Games", author: "Suzanne Collins", book_type: :audiobook)
    hg_audio_blank_request = Request.create!(book: hg_audio_blank, user: @user, status: :pending, language: "en")
    cf01_audio = SearchResult.new(title: "Suzanne Collins - [Catching Fire 01] - The Hunger Games English M4B", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(cf01_audio, hg_audio_blank_request)
    assert_equal false, ReleaseScorer.score(cf01_audio, hg_audio_blank_request).breakdown[:auto_select_allowed]

    ms01_audio = SearchResult.new(title: "Stephenie Meyer - [Midnight Sun 01] - Twilight English M4B", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(ms01_audio, twilight_request)
    assert_equal false, ReleaseScorer.score(ms01_audio, twilight_request).breakdown[:auto_select_allowed]

    hobbit_pos0_ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, series_position: "0", book_type: :ebook)
    hobbit_pos0_request = Request.create!(book: hobbit_pos0_ebook, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - [Lord of the Rings 02] - The Hobbit English EPUB", { "series" => "The Lord of the Rings" }, true ],
      [ "J. R. R. Tolkien - [Lord of the Rings 00] - The Hobbit English EPUB", nil, true ],
      [ "J. R. R. Tolkien - [Lord of the Rings 00] - The Hobbit English EPUB", { "series" => "The Lord of the Rings" }, false ]
    ].each do |title, payload, expected_extra|
      candidate = SearchResult.new(title: title, seeders: 25, provider_payload: payload)
      score = ReleaseScorer.score(candidate, hobbit_pos0_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(candidate, hobbit_pos0_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], title
    end

    oathbringer = Book.create!(title: "Oathbringer", author: "Brandon Sanderson", series: nil, series_position: "3", book_type: :ebook)
    oathbringer_request = Request.create!(book: oathbringer, user: @user, status: :pending, language: "en")
    oath_uncorroborated = SearchResult.new(title: "Brandon Sanderson - [The Hero of Ages 03] - Oathbringer English EPUB", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(oath_uncorroborated, oathbringer_request)
    assert_equal false, ReleaseScorer.score(oath_uncorroborated, oathbringer_request).breakdown[:auto_select_allowed]
    oath_match = SearchResult.new(
      title: "Brandon Sanderson - [Stormlight Archive 03] - Oathbringer English EPUB",
      provider_payload: { "series" => "Stormlight Archive" },
      seeders: 25
    )
    assert_equal false, ReleaseScorer.extra_title_words?(oath_match, oathbringer_request)
    assert_equal true, ReleaseScorer.score(oath_match, oathbringer_request).breakdown[:auto_select_allowed]

    multi_narrator_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Rob Inglis, Andy Serkis", book_type: :audiobook)
    multi_narrator_request = Request.create!(book: multi_narrator_book, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit English [Andy Serkis].M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ]
    ].each do |title, expected_extra|
      candidate = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(candidate, multi_narrator_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(candidate, multi_narrator_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], title
    end

    inverted_narrator_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "de la Cruz, María Elena", book_type: :audiobook)
    inverted_narrator_request = Request.create!(book: inverted_narrator_book, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit English [María Elena].M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [de la Cruz].M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [de Elena].M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [de la Cruz María Elena].M4B", false ]
    ].each do |title, expected_extra|
      candidate = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(candidate, inverted_narrator_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(candidate, inverted_narrator_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], title
    end

    hobbit_ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    de_ebook_request = Request.create!(book: hobbit_ebook, user: @user, status: :pending, language: "de")
    [
      [ "J. R. R. Tolkien - The Hobbit German [Lektüreschlüssel Komplett 01] EPUB", nil, true ],
      [ "J. R. R. Tolkien - [Mittelerde 01] - The Hobbit German EPUB", { "series" => "Mittelerde" }, false ]
    ].each do |title, payload, expected_extra|
      candidate = SearchResult.new(title: title, seeders: 25, provider_payload: payload)
      score = ReleaseScorer.score(candidate, de_ebook_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(candidate, de_ebook_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], title
    end

    [
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English Unabridged [Chaptered] M4B", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English Unabridged (Chaptered) M4B", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English.Unabridged.[Chaptered].M4B", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English_Unabridged_[Chaptered]_M4B", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English [\tChaptered\t] M4B", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English Chaptered M4B", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English Chaptered.m4b", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English (Unabridged, Chaptered) M4B", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered, 128 kbps]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English [M4B Chaptered]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Unabridged/Chaptered]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered/Unabridged]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered/128 kbps]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered|Unabridged]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered, 128 kbps]-[Unabridged]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered]-[Unabridged]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Unabridged]-[Chaptered]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered]-[128 kbps]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered: 128 kbps]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Unabridged+Chaptered]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Unabridged&Chaptered]", false ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B-[Chaptered]", true ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered (128 kbps)]-xpost.m4b", true ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B [Chaptered, 128 kbps]-xpost.m4b", true ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English [Chapter 2] M4B", true ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED", true ],
      [ hobbit_request, "[CHAPTERED] J. R. R. Tolkien - The Hobbit English M4B", true ],
      [ hobbit_request, "J. R. R. Tolkien - The Hobbit [English] M4B [CHAPTERED]-xpost.m4b [retail]", true ],
      [ Request.create!(book: hobbit_ebook, user: @user, status: :pending, language: "en"), "J. R. R. Tolkien - The Hobbit English [Chaptered] EPUB", true ]
    ].each do |req, title, expected_extra|
      nzb_candidate = SearchResult.new(title: title, download_url: "http://example.com/hobbit.nzb", seeders: nil)
      score = ReleaseScorer.score(nzb_candidate, req)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(nzb_candidate, req), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], title
    end

    prowlarr_uncorroborated = SearchResult.new(
      title: "J R R Tolkien - [Lord of the Rings 00] - The Hobbit (retail) (epub)",
      download_url: "http://example.com/hobbit-lotr00.nzb",
      seeders: nil
    )
    en_hobbit_ebook_req = Request.create!(book: hobbit_ebook, user: @user, status: :pending, language: "en")
    uncorroborated_score = ReleaseScorer.score(prowlarr_uncorroborated, en_hobbit_ebook_req)
    assert_equal 100, uncorroborated_score.breakdown[:title]
    assert_equal true, ReleaseScorer.extra_title_words?(prowlarr_uncorroborated, en_hobbit_ebook_req)
    assert_equal false, uncorroborated_score.breakdown[:auto_select_allowed]

    hash_series_candidate = SearchResult.new(
      title: "Brandon Sanderson - [Stormlight Archive 03] - Oathbringer English EPUB",
      provider_payload: { "series" => { "name" => "Stormlight Archive" } },
      seeders: 25
    )
    assert_equal false, ReleaseScorer.extra_title_words?(hash_series_candidate, oathbringer_request)
    assert_equal true, ReleaseScorer.score(hash_series_candidate, oathbringer_request).breakdown[:auto_select_allowed]

    hash_narrator_candidate = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B",
      provider_payload: { "narrator" => { "name" => "Andy Serkis" } },
      seeders: 25
    )
    assert_equal false, ReleaseScorer.extra_title_words?(hash_narrator_candidate, hobbit_request)
    assert_equal true, ReleaseScorer.score(hash_narrator_candidate, hobbit_request).breakdown[:auto_select_allowed]

    field_count = 64
    series_names = Array.new(field_count) { |i| "Unmatched Series #{(i + 1).to_s.tr('0123456789', 'abcdefghij')}" }
    pre_tags = Array.new(field_count) { |i| "[Candidate Tag #{(i + 1).to_s.tr('0123456789', 'klmnopqrst')} 01]" }.join(" ")
    scaling_candidate = SearchResult.new(
      title: "#{pre_tags} J. R. R. Tolkien - The Hobbit English M4B",
      provider_payload: { "series" => series_names },
      seeders: 25
    )
    scorer = ReleaseScorer.new(scaling_candidate, hobbit_request)
    norm_calls = 0
    original_norm = scorer.method(:normalized_series_forms)
    scorer.define_singleton_method(:normalized_series_forms) do |text|
      norm_calls += 1
      original_norm.call(text)
    end
    assert_equal true, scorer.send(:extra_title_words?)
    assert_operator norm_calls, :<=, field_count * 2

    shared_narrators = Array.new(field_count) { |i| "John Mid#{(i + 1).to_s.tr('0123456789', 'abcdefghij')} Smith" }
    implausible_tags = Array.new(field_count) { "[Unabridged Audio English]" }.join(" ")
    implausible_res = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit #{implausible_tags} M4B",
      provider_payload: { "narrators" => shared_narrators },
      seeders: 25
    )
    implausible_scorer = ReleaseScorer.new(implausible_res, hobbit_request)
    corrob_calls = 0
    original_corrob = implausible_scorer.method(:corroborated_narrator_match?)
    implausible_scorer.define_singleton_method(:corroborated_narrator_match?) do |text|
      corrob_calls += 1
      original_corrob.call(text)
    end
    implausible_scorer.send(:extra_title_words?)
    assert_equal 0, corrob_calls

    jej_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "James Earl Jones", book_type: :audiobook)
    jej_request = Request.create!(book: jej_book, user: @user, status: :pending, language: "en")
    [
      [ "J. R. R. Tolkien - The Hobbit English [John Edward Jones] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [James Edward Jones] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [John E. Jones] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [John Jones] M4B", true ],
      [ "J. R. R. Tolkien - The Hobbit English [J. E. Jones] M4B", false ],
      [ "J. R. R. Tolkien - The Hobbit English [James E. Jones] M4B", false ]
    ].each do |title, expected_extra|
      candidate = SearchResult.new(title: title, seeders: 25)
      score = ReleaseScorer.score(candidate, jej_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(candidate, jej_request), title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], title
    end

    mj_provider_bad = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English [Mary Jo Smith] M4B",
      provider_payload: { "narrators" => [ "Mary Jane Smith" ] },
      seeders: 25
    )
    assert_equal true, ReleaseScorer.extra_title_words?(mj_provider_bad, hobbit_request)
    assert_equal false, ReleaseScorer.score(mj_provider_bad, hobbit_request).breakdown[:auto_select_allowed]

    [
      [ "AJ Beckles", "J. R. R. Tolkien - The Hobbit English [A.Q. Beckles] M4B", true ],
      [ "AJ Beckles", "J. R. R. Tolkien - The Hobbit English [A. Beckles] M4B", true ],
      [ "AJ Beckles", "J. R. R. Tolkien - The Hobbit English [Andrew Beckles] M4B", true ],
      [ "AJ Beckles", "J. R. R. Tolkien - The Hobbit English [Al Beckles] M4B", true ],
      [ "AJ Beckles", "J. R. R. Tolkien - The Hobbit English [Andrew Quinn Beckles] M4B", true ],
      [ "AJ Beckles", "J. R. R. Tolkien - The Hobbit English [A.J. Beckles] M4B", false ],
      [ "AJ Beckles", "J. R. R. Tolkien - The Hobbit English [AJ Beckles] M4B", false ],
      [ "AJ Beckles", "J. R. R. Tolkien - The Hobbit English [Andrew John Beckles] M4B", false ],
      [ "A.J. Beckles", "J. R. R. Tolkien - The Hobbit English [AJ Beckles] M4B", false ],
      [ "A.J. Beckles", "J. R. R. Tolkien - The Hobbit English [A.Q. Beckles] M4B", true ],
      [ "A.Q. Beckles", "J. R. R. Tolkien - The Hobbit English [AJ Beckles] M4B", true ],
      [ "A. Beckles", "J. R. R. Tolkien - The Hobbit English [AJ Beckles] M4B", true ],
      [ "Andrew John Beckles", "J. R. R. Tolkien - The Hobbit English [AJ Beckles] M4B", false ],
      [ "Charles David Smith", "J. R. R. Tolkien - The Hobbit English [CD Smith] M4B", true ],
      [ "Andrew Lewis Smith", "J. R. R. Tolkien - The Hobbit English [Al Smith] M4B", true ],
      [ "Al Smith", "J. R. R. Tolkien - The Hobbit English [Andrew Lewis Smith] M4B", true ],
      [ "Al Smith", "J. R. R. Tolkien - The Hobbit English [Alice Lee Smith] M4B", true ],
      [ "Alice Lee Smith", "J. R. R. Tolkien - The Hobbit English [Al Smith] M4B", true ],
      [ "Al Smith", "J. R. R. Tolkien - The Hobbit English [A. Smith] M4B", false ],
      [ "A. Smith", "J. R. R. Tolkien - The Hobbit English [Al Smith] M4B", false ],
      [ "AL SMITH", "J. R. R. Tolkien - The Hobbit English [Al Smith] M4B", false ],
      [ "AL SMITH", "J. R. R. Tolkien - The Hobbit English [Alice Lee Smith] M4B", true ],
      [ "rob inglis, andy serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "rob inglis, andy serkis", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "rob inglis, andy serkis", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Rob Inglis; Andy Serkis; Cher", "J. R. R. Tolkien - The Hobbit English [Rob Cher] M4B", true ],
      [ "Rob Inglis; Andy Serkis; Cher", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis; Andy Serkis; Cher", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Rob Inglis and Cher", "J. R. R. Tolkien - The Hobbit English [Rob Cher] M4B", true ],
      [ "Rob Inglis and Cher", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis, Andy Serkis, Cher", "J. R. R. Tolkien - The Hobbit English [Rob Cher] M4B", true ],
      [ "Rob Inglis, Andy Serkis, Cher", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis, Andy Serkis, Cher", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Rob Inglis, Andy Serkis, and Cher", "J. R. R. Tolkien - The Hobbit English [Rob Cher] M4B", true ],
      [ "Rob Inglis, Andy Serkis, and Cher", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis, Cher", "J. R. R. Tolkien - The Hobbit English [Rob Cher] M4B", true ],
      [ "Rob Inglis, Cher, Madonna", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis, Cher, Madonna", "J. R. R. Tolkien - The Hobbit English [Rob Cher] M4B", true ],
      [ "Rob Inglis, Cher, Madonna", "J. R. R. Tolkien - The Hobbit English [Rob Madonna] M4B", true ],
      [ "Rob Inglis, Cher, and Madonna", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis, Cher, and Madonna", "J. R. R. Tolkien - The Hobbit English [Rob Madonna] M4B", true ],
      [ "Rob Inglis, Cher and Madonna", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis, Cher and Madonna", "J. R. R. Tolkien - The Hobbit English [Rob Madonna] M4B", true ],
      [ "King, Martin Luther, Jr.", "J. R. R. Tolkien - The Hobbit English [King Jr] M4B", true ],
      [ "Rob Inglis, Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Abridged] [Andy Serkis] M4B", true ],
      [ "Rob Inglis, Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] [Abridged] M4B", true ],
      [ "Rob Inglis, Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Abridged Edition] [Andy Serkis] M4B", true ],
      [ "Rob Inglis and Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Abridged] [Andy Serkis] M4B", true ],
      [ "Rob Inglis und Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Abridged] [Andy Serkis] M4B", true ],
      [ "Rob Inglis, Full Cast", "J. R. R. Tolkien - The Hobbit English [Full Cast] M4B", true ],
      [ "Rob Inglis, Full Cast", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis / Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Abridged] [Andy Serkis] M4B", true ],
      [ "Rob Inglis / Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Rob Inglis / Full Cast", "J. R. R. Tolkien - The Hobbit English [Full Cast] M4B", true ],
      [ "Rob Inglis / Full Cast", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rene\u0301e Smith", "J. R. R. Tolkien - The Hobbit English [Rene Smith] M4B", true ],
      [ "Rene\u0301e Smith", "J. R. R. Tolkien - The Hobbit English [Ren\u00E9e Smith] M4B", false ],
      [ "Andre\u0301a Smith", "J. R. R. Tolkien - The Hobbit English [Andre Smith] M4B", true ],
      [ "Andre\u0301a Smith", "J. R. R. Tolkien - The Hobbit English [Andr\u00E9a Smith] M4B", false ],
      [ "John Mun\u0303oz", "J. R. R. Tolkien - The Hobbit English [John Oz] M4B", true ],
      [ "John Mun\u0303oz", "J. R. R. Tolkien - The Hobbit English [John Mu\u00F1oz] M4B", false ],
      [ "Rob Inglis\u2014Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\u2014Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis\u2013Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\u2013Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Rob Inglis\u2014 Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis \u2014Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis alongside Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "rob inglis alongside andy serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis plus Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis plays Bilbo Baggins", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B", true ],
      [ "Rob Inglis als Bilbo Baggins", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B", true ],
      [ "Rob Inglis como Bilbo Baggins", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B", true ],
      [ "Rob plays Bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "rob plays bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "Rob Plays Bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "ROB PLAYS BILBO", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "cher plus madonna", "J. R. R. Tolkien - The Hobbit English [Cher Madonna] M4B", true ],
      [ "Cher Plus Madonna", "J. R. R. Tolkien - The Hobbit English [Cher Madonna] M4B", true ],
      [ "rob als bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "rob como bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "rob alongside bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "Rob Inglis-Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis-Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob I. Serkis] M4B", true ],
      [ "Rob Inglis-Andy Serkis", "J. R. R. Tolkien - The Hobbit English [R. I. Serkis] M4B", true ],
      [ "Rob Inglis\u2010Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob I. Serkis] M4B", true ],
      [ "Rob Inglis\u2011Andy Serkis", "J. R. R. Tolkien - The Hobbit English [R. I. Serkis] M4B", true ],
      [ "Rob Inglis- Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob I. A. Serkis] M4B", true ],
      [ "Rob Inglis- Andy Serkis", "J. R. R. Tolkien - The Hobbit English [R. I. A. Serkis] M4B", true ],
      [ "Rob Inglis -Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob I. A. Serkis] M4B", true ],
      [ "Rob Inglis -Andy Serkis", "J. R. R. Tolkien - The Hobbit English [R. I. A. Serkis] M4B", true ],
      [ "Rob Inglis\u2010 Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob I. A. Serkis] M4B", true ],
      [ "Rob Inglis \u2011Andy Serkis", "J. R. R. Tolkien - The Hobbit English [R. I. A. Serkis] M4B", true ],
      [ "Rob Inglis- Serkis", "J. R. R. Tolkien - The Hobbit English [Rob I. Serkis] M4B", true ],
      [ "Rob Portrays Bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "rob portrays bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "ROB PORTRAYS BILBO", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "Rob Is Bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "Rob Depicts Bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B", true ],
      [ "James E. Jones", "J. R. R. Tolkien - The Hobbit English [James Jones] M4B", false ],
      [ "Daniel Day-Lewis", "J. R. R. Tolkien - The Hobbit English [Daniel Day\u2010Lewis] M4B", false ],
      [ "Daniel Day-Lewis", "J. R. R. Tolkien - The Hobbit English [Daniel Day\u2011Lewis] M4B", false ],
      [ "John O'Connor", "J. R. R. Tolkien - The Hobbit English [John O`Connor] M4B", false ],
      [ "John O'Connor", "J. R. R. Tolkien - The Hobbit English [John O\u00B4Connor] M4B", false ],
      [ "John O'Connor", "J. R. R. Tolkien - The Hobbit English [John O\u2032Connor] M4B", false ],
      [ "Robert Downey Jr.", "J. R. R. Tolkien - The Hobbit English [R. Downey Jr.] M4B", false ],
      [ "Robert Downey Jr.", "J. R. R. Tolkien - The Hobbit English [Robert Downey Jr.] M4B", false ],
      [ "Robert Downey Jr.", "J. R. R. Tolkien - The Hobbit English [Robert Jr.] M4B", true ],
      [ "Rob Inglis and\u00A0Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis and\u00A0Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis\u00A0und\u00A0Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\u00A0und\u00A0Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Rob Inglis\u202FET\u202FAndy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\u202FET\u202FAndy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis\u00A0\u2014\u00A0Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\u00A0\u2014\u00A0Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Rob Inglis\u2028Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\u2028Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis with Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis as Bilbo Baggins", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B", true ],
      [ "Rob Inglis (Bilbo Baggins)", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B", true ],
      [ "Rob Inglis und Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis und Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis und Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Rob Inglis et Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis et Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis y Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis y Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Rob Inglis e Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\nAndy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\nAndy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B", false ],
      [ "Rob Inglis \u2022 Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\u3001Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", true ],
      [ "Rob Inglis\u3001Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B", false ],
      [ "Catherine O'Hara", "J. R. R. Tolkien - The Hobbit English [Catherine Hara] M4B", true ],
      [ "Catherine O'Hara", "J. R. R. Tolkien - The Hobbit English [Catherine O'Hara] M4B", false ],
      [ "Catherine O'Hara", "J. R. R. Tolkien - The Hobbit English [C. O'Hara] M4B", false ],
      [ "Daniel Day-Lewis", "J. R. R. Tolkien - The Hobbit English [Daniel Lewis] M4B", true ],
      [ "Daniel Day-Lewis", "J. R. R. Tolkien - The Hobbit English [Daniel Day-Lewis] M4B", false ],
      [ "Daniel Day-Lewis", "J. R. R. Tolkien - The Hobbit English [D. Day-Lewis] M4B", false ],
      [ "John O'Connor", "J. R. R. Tolkien - The Hobbit English [John Oliver Connor] M4B", true ],
      [ "John O'Connor", "J. R. R. Tolkien - The Hobbit English [John Connor] M4B", true ],
      [ "John O'Connor", "J. R. R. Tolkien - The Hobbit English [John Oconnor] M4B", false ],
      [ "John O'Connor", "J. R. R. Tolkien - The Hobbit English [J. O\u2019Connor] M4B", false ],
      [ "John O\uFF07Connor", "J. R. R. Tolkien - The Hobbit English [John Oliver Connor] M4B", true ],
      [ "John O\uFF07Connor", "J. R. R. Tolkien - The Hobbit English [John Connor] M4B", true ],
      [ "John O\uFF07Connor", "J. R. R. Tolkien - The Hobbit English [John O'Connor] M4B", false ],
      [ "John O`Connor", "J. R. R. Tolkien - The Hobbit English [John Oliver Connor] M4B", true ],
      [ "John O\u00B4Connor", "J. R. R. Tolkien - The Hobbit English [John Oliver Connor] M4B", true ],
      [ "John O\u2032Connor", "J. R. R. Tolkien - The Hobbit English [John Oliver Connor] M4B", true ],
      [ "John Oliver Connor", "J. R. R. Tolkien - The Hobbit English [John O'Connor] M4B", true ],
      [ "John Connor", "J. R. R. Tolkien - The Hobbit English [John O'Connor] M4B", true ],
      [ "Robert Downey Jr", "J. R. R. Tolkien - The Hobbit English [Robert Jr] M4B", true ],
      [ "Robert Downey Jr.", "J. R. R. Tolkien - The Hobbit English [Robert Jr] M4B", true ],
      [ "Robert Downey Sr.", "J. R. R. Tolkien - The Hobbit English [Robert Sr] M4B", true ],
      [ "Robert Downey Jr", "J. R. R. Tolkien - The Hobbit English [Robert Downey Jr] M4B", false ],
      [ "Robert Downey Jr.", "J. R. R. Tolkien - The Hobbit English [R. Downey Jr] M4B", false ],
      [ "Robert Jr", "J. R. R. Tolkien - The Hobbit English [Robert Downey Jr] M4B", true ],
      [ "\u00D3scar de la Fuente", "J. R. R. Tolkien - The Hobbit English [\u00D3scar Fuente] M4B", true ],
      [ "\u00D3scar de la Fuente", "J. R. R. Tolkien - The Hobbit English [\u00D3scar D. L. Fuente] M4B", true ],
      [ "\u00D3scar de la Fuente", "J. R. R. Tolkien - The Hobbit English [O. de la Fuente] M4B", false ]
    ].each do |recorded_narrator, title, expected_extra|
      narr_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: recorded_narrator, book_type: :audiobook)
      narr_request = Request.create!(book: narr_book, user: @user, status: :pending, language: "en")
      book_candidate = SearchResult.new(title: title, download_url: "http://example.com/narr.nzb", seeders: nil)
      book_score = ReleaseScorer.score(book_candidate, narr_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(book_candidate, narr_request), "book=#{recorded_narrator} title=#{title}"
      assert_equal !expected_extra, book_score.breakdown[:auto_select_allowed], "book=#{recorded_narrator} title=#{title}"

      provider_candidate = SearchResult.new(
        title: title,
        download_url: "http://example.com/narr-prov.nzb",
        seeders: nil,
        provider_payload: { "narrators" => [ recorded_narrator ] }
      )
      provider_score = ReleaseScorer.score(provider_candidate, hobbit_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(provider_candidate, hobbit_request), "provider=#{recorded_narrator} title=#{title}"
      assert_equal !expected_extra, provider_score.breakdown[:auto_select_allowed], "provider=#{recorded_narrator} title=#{title}"
    end

    uncorroborated_compact = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English [AJ Beckles] M4B",
      download_url: "http://example.com/uncorroborated-compact.nzb",
      seeders: nil
    )
    assert_equal true, ReleaseScorer.extra_title_words?(uncorroborated_compact, hobbit_request)
    assert_equal false, ReleaseScorer.score(uncorroborated_compact, hobbit_request).breakdown[:auto_select_allowed]

    plausible_res = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English M4B",
      provider_payload: { "narrators" => shared_narrators },
      seeders: 25
    )
    plausible_scorer = ReleaseScorer.new(plausible_res, hobbit_request)
    plausible_corrob_calls = 0
    key_lookups = 0
    original_plausible_corrob = plausible_scorer.method(:corroborated_narrator_match?)
    plausible_scorer.define_singleton_method(:corroborated_narrator_match?) do |text|
      plausible_corrob_calls += 1
      original_plausible_corrob.call(text)
    end
    original_lookup = plausible_scorer.method(:narrator_abbreviation_lookup_keys)
    plausible_scorer.define_singleton_method(:narrator_abbreviation_lookup_keys) do |tokens|
      keys = original_lookup.call(tokens)
      key_lookups += keys.length
      keys
    end
    field_count.times do |i|
      candidate_name = "John Midval#{(i + 1).to_s.tr('0123456789', 'bcdfghjklm')}a Smith"
      assert_equal false, plausible_scorer.send(:plausible_bare_narrator_name?, candidate_name)
    end
    assert_equal field_count, plausible_corrob_calls
    assert_equal field_count * 4, key_lookups

    many_chaptered = SearchResult.new(
      title: "J. R. R. Tolkien - The Hobbit English #{'Chaptered ' * 2048}M4B",
      download_url: "http://example.com/hobbit-many-chaptered.nzb",
      seeders: nil
    )
    chaptered_scorer = ReleaseScorer.new(many_chaptered, hobbit_request)
    bracket_passes = 0
    original_brackets = chaptered_scorer.method(:vetoed_chaptered_mask)
    chaptered_scorer.define_singleton_method(:vetoed_chaptered_mask) do |src|
      bracket_passes += 1
      original_brackets.call(src)
    end
    assert_equal false, chaptered_scorer.send(:unprotected_chaptered_token?, many_chaptered.title)
    assert_equal 1, bracket_passes

    ebook_req = Request.create!(book: hobbit_ebook, user: @user, status: :pending, language: "en")
    [
      "J. R. R. Tolkien - The Hobbit English.wav",
      "J. R. R. Tolkien - The Hobbit English [WAV]",
      "J. R. R. Tolkien - The Hobbit English [ALAC]",
      "J. R. R. Tolkien - The Hobbit English WAV-GROUP-xpost.wav",
      "J. R. R. Tolkien - The Hobbit English [Unabr]",
      "J. R. R. Tolkien - The Hobbit English [Audio CD] [128 kbps]-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English (75th Anniversary Edition) [Audio CD] [128 kbps]",
      "J. R. R. Tolkien - The Hobbit English retail-OPUS-xpost.zip [128 kbps]",
      "J. R. R. Tolkien - The Hobbit English retail-OPUS-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English [8 CDs] [128 kb/s]-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English [8 CDs] [128kb/s]-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English [8 CDs] [128.kbps]-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English [8 CDs] [128-kbps]-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English [8 CDs] [128_kbps]-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English [8 CDs] [12 hours]-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English (75th Anniversary Edition) [8 CDs] [12 hours]",
      "J. R. R. Tolkien - The Hobbit English retail-AudioCD-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3CD-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3VBR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-VBRMP3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3CBR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3128kbps-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-AudibleRip-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-AudiobookMP3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-AudioBookRip-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-AudioMP3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CDMP3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3Stereo-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-StereoMP3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3Mono-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-FLACStereo-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3Unabridged-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-UnabridgedMP3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-M4BUnabridged-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-M4BSingleFile-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-SingleFileM4B-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3V0-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3V2-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3JointStereo-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3LAME-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3VBRV0-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3Pro-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English [128 kb/s]",
      "J. R. R. Tolkien - The Hobbit English [\u0661\u0662\u0668 kbps]-xpost.zip"
    ].each do |audio_title|
      ebook_candidate = SearchResult.new(title: audio_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_candidate, ebook_req), "ebook #{audio_title}"
      assert_equal false, ReleaseScorer.score(ebook_candidate, ebook_req).breakdown[:auto_select_allowed], "ebook #{audio_title}"

      audio_candidate = SearchResult.new(title: audio_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(audio_candidate, hobbit_request), "audiobook #{audio_title}"
      assert_equal true, ReleaseScorer.score(audio_candidate, hobbit_request).breakdown[:auto_select_allowed], "audiobook #{audio_title}"
    end

    [
      "J. R. R. Tolkien - The Hobbit English (Kindle Edition)",
      "J. R. R. Tolkien - The Hobbit English [Kindle Edition] (retail)",
      "J. R. R. Tolkien - The Hobbit English retail-EPUB3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-EPUB2-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-EPUBv3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-EPUBv2-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ScannedPDF-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ePubDRM-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-TruePDF-xpost.zip"
    ].each do |ebook_only_title|
      audio_candidate = SearchResult.new(title: ebook_only_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_candidate, hobbit_request), "audiobook #{ebook_only_title}"
      assert_equal false, ReleaseScorer.score(audio_candidate, hobbit_request).breakdown[:auto_select_allowed], "audiobook #{ebook_only_title}"

      ebook_candidate = SearchResult.new(title: ebook_only_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(ebook_candidate, ebook_req), "ebook #{ebook_only_title}"
      assert_equal true, ReleaseScorer.score(ebook_candidate, ebook_req).breakdown[:auto_select_allowed], "ebook #{ebook_only_title}"
    end

    neutral_audio_edition = SearchResult.new(title: "J. R. R. Tolkien - The Hobbit English (75th Anniversary Edition)", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(neutral_audio_edition, hobbit_request)
    assert_equal true, ReleaseScorer.score(neutral_audio_edition, hobbit_request).breakdown[:auto_select_allowed]

    ebook_node = SearchResult.new(title: "J. R. R. Tolkien - The Hobbit English retail-NODE-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ebook_node, ebook_req)
    assert_equal true, ReleaseScorer.score(ebook_node, ebook_req).breakdown[:auto_select_allowed]

    ebook_saga = SearchResult.new(title: "J. R. R. Tolkien - The Hobbit English EPUB-SAGA-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ebook_saga, ebook_req)
    assert_equal true, ReleaseScorer.score(ebook_saga, ebook_req).breakdown[:auto_select_allowed]

    hg_ebook_series = Book.create!(title: "The Hunger Games", author: "Suzanne Collins", series: "The Hunger Games", series_position: "1", book_type: :ebook)
    hg_ebook_series_req = Request.create!(book: hg_ebook_series, user: @user, status: :pending, language: "en")
    %w[
      Trilogy Duology TrilogyPack CompleteSaga BookPack ThreeBookSet TwoBookSet BookSet3
      FullSeriesPack MultiBookPack Novels1to3 Quadrilogy SeriesComplete
      CompletePack FullPack FullSet CollectedSet CompleteBox FullBox Novels1and2 RetailThreeBookSet
      Retail3Books SetOfThree Novels1and2and3 ThreeInOne TwoBooksInOne ThreeNovelsInOne NovelsOneAndTwo
    ].each do |col_label|
      ebook_col = SearchResult.new(title: "Suzanne Collins - The Hunger Games English EPUB-#{col_label}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_col, hg_ebook_series_req), col_label
      assert_equal false, ReleaseScorer.score(ebook_col, hg_ebook_series_req).breakdown[:auto_select_allowed], col_label

      audio_col = SearchResult.new(title: "Suzanne Collins - The Hunger Games English M4B-#{col_label}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_col, hg_audio_request), col_label
      assert_equal false, ReleaseScorer.score(audio_col, hg_audio_request).breakdown[:auto_select_allowed], col_label
    end

    hobbit_comic = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :comicbook)
    hobbit_comic_req = Request.create!(book: hobbit_comic, user: @user, status: :pending, language: "en")
    %w[
      ScannedCBZ CBZDigital CBZ2024 CBZRetail RetailCBZ CBZRip
      ScannedCBR CBRScans ScansCBR CBRC2C C2CCBR NoAdsCBR
      CBRScansOCR CBRFullScan CBRC2C300dpi
    ].each do |cbz_label|
      cbz_title = "J. R. R. Tolkien - The Hobbit English retail-#{cbz_label}-xpost.zip"
      ebook_cbz = SearchResult.new(title: cbz_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_cbz, ebook_req), "ebook #{cbz_label}"
      assert_equal false, ReleaseScorer.score(ebook_cbz, ebook_req).breakdown[:auto_select_allowed], "ebook #{cbz_label}"

      audio_cbz = SearchResult.new(title: cbz_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_cbz, hobbit_request), "audiobook #{cbz_label}"
      assert_equal false, ReleaseScorer.score(audio_cbz, hobbit_request).breakdown[:auto_select_allowed], "audiobook #{cbz_label}"

      comic_cbz = SearchResult.new(title: cbz_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(comic_cbz, hobbit_comic_req), "comicbook #{cbz_label}"
      assert_equal true, ReleaseScorer.score(comic_cbz, hobbit_comic_req).breakdown[:auto_select_allowed], "comicbook #{cbz_label}"
    end

    %w[cbz cbr epub pdf].each do |bad_ext|
      bad_ext_res = SearchResult.new(title: "Suzanne Collins - The Hunger Games English M4B-NODE-xpost.#{bad_ext}", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(bad_ext_res, hg_audio_request), bad_ext
      assert_equal false, ReleaseScorer.score(bad_ext_res, hg_audio_request).breakdown[:auto_select_allowed], bad_ext
    end
    %w[m4b zip].each do |good_ext|
      good_ext_res = SearchResult.new(title: "Suzanne Collins - The Hunger Games English M4B-NODE-xpost.#{good_ext}", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(good_ext_res, hg_audio_request), good_ext
      assert_equal true, ReleaseScorer.score(good_ext_res, hg_audio_request).breakdown[:auto_select_allowed], good_ext
    end
    [
      "Suzanne Collins - The Hunger Games English M4B [128 CBR]",
      "Suzanne Collins - The Hunger Games English M4B [CBR 128]",
      "Suzanne Collins - The Hunger Games English M4B.CBR.128kbps.m4b",
      "Suzanne Collins - The Hunger Games English M4B.128kbps.CBR.m4b",
      "Suzanne Collins - The Hunger Games English M4B.CBR.128.m4b",
      "Suzanne Collins - The Hunger Games English M4B.CBR.24kbps.m4b",
      "Suzanne Collins - The Hunger Games English M4B.24kbps.CBR.m4b",
      "Suzanne Collins - The Hunger Games English M4B.CBR.40kbps.m4b",
      "Suzanne Collins - The Hunger Games English M4B.40kbps.CBR.m4b",
      "Suzanne Collins - The Hunger Games English M4B.128kbps.CBR-NODE",
      "Suzanne Collins - The Hunger Games English M4B.128kbps.CBR-NODE.zip"
    ].each do |audio_cbr_title|
      audio_cbr_res = SearchResult.new(title: audio_cbr_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(audio_cbr_res, hg_audio_request), audio_cbr_title
      assert_equal true, ReleaseScorer.score(audio_cbr_res, hg_audio_request).breakdown[:auto_select_allowed], audio_cbr_title
    end

    [
      "Suzanne Collins - The Hunger Games English Unabridged [CBZ]-xpost.zip",
      "Suzanne Collins - The Hunger Games English Unabridged [EPUB]-xpost.zip",
      "Suzanne Collins - The Hunger Games English M4B [CBZ]-xpost.zip",
      "Suzanne Collins - The Hunger Games English M4B CBZ-NODE-xpost.zip",
      "Suzanne Collins - The Hunger Games English M4B-NODE-xpost [EPUB].zip",
      "Suzanne Collins - The Hunger Games English M4B [PDF] (75th Anniversary Edition)",
      "Suzanne Collins - The Hunger Games English M4B (75th Anniversary Edition) [128].cbr",
      "Suzanne Collins - The Hunger Games English M4B (75th Anniversary Edition) 128.cbr",
      "Suzanne Collins - The Hunger Games English M4B.128kbps.CBR-Trilogy.zip"
    ].each do |mixed_audio_title|
      mixed_res = SearchResult.new(title: mixed_audio_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(mixed_res, hg_audio_request), mixed_audio_title
      assert_equal false, ReleaseScorer.score(mixed_res, hg_audio_request).breakdown[:auto_select_allowed], mixed_audio_title
    end

    watchmen_comic = Book.create!(title: "Watchmen", author: "Alan Moore", book_type: :comicbook)
    watchmen_req = Request.create!(book: watchmen_comic, user: @user, status: :pending, language: "en")
    [
      "Alan Moore - Watchmen English CBR",
      "Alan Moore - Watchmen English.cbr",
      "Alan Moore - Watchmen English (retail).cbr",
      "Alan Moore - Watchmen English 1987.cbr",
      "Alan Moore - Watchmen English 1987 CBR",
      "Alan Moore - Watchmen English CBR 1987",
      "Alan Moore - Watchmen English 2024.CBR",
      "Alan Moore - Watchmen English CBR-2024",
      "Alan Moore - Watchmen English CBZ",
      "Alan Moore - Watchmen English (retail).cbz"
    ].each do |comic_title|
      comic_candidate = SearchResult.new(title: comic_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(comic_candidate, watchmen_req), comic_title
      assert_equal true, ReleaseScorer.score(comic_candidate, watchmen_req).breakdown[:auto_select_allowed], comic_title
    end

    [
      "Alan Moore - Watchmen English 1987.cbr [128 kbps]",
      "Alan Moore - Watchmen English 128 CBR",
      "Alan Moore - Watchmen English CBR 128"
    ].each do |bad_comic_title|
      bad_comic = SearchResult.new(title: bad_comic_title, seeders: 25)
      assert_equal true, ReleaseScorer.new(bad_comic, watchmen_req).send(:unprotected_audio_format_cue_for_non_audiobook?, bad_comic_title), bad_comic_title
      assert_equal false, ReleaseScorer.score(bad_comic, watchmen_req).breakdown[:auto_select_allowed], bad_comic_title
    end

    opus_book = Book.create!(title: "Opus", author: "J. R. R. Tolkien", book_type: :ebook)
    opus_req = Request.create!(book: opus_book, user: @user, status: :pending, language: "en")
    opus_epub = SearchResult.new(title: "J. R. R. Tolkien - Opus (75th Anniversary Edition) English EPUB", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(opus_epub, opus_req)
    assert_equal true, ReleaseScorer.score(opus_epub, opus_req).breakdown[:auto_select_allowed]

    discworld_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    discworld_ebook_req = Request.create!(book: discworld_ebook, user: @user, status: :pending, language: "en")
    discworld_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
    discworld_audio_req = Request.create!(book: discworld_audio, user: @user, status: :pending, language: "en")

    [
      "[#2] Terry Pratchett - The Colour of Magic English EPUB",
      "[02] Terry Pratchett - The Colour of Magic English EPUB",
      "Terry Pratchett [#2] - The Colour of Magic English EPUB",
      "Terry Pratchett [02] - The Colour of Magic English EPUB"
    ].each do |wrong_pre_title|
      ebook_wrong = SearchResult.new(title: wrong_pre_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_wrong, discworld_ebook_req), wrong_pre_title
      assert_equal false, ReleaseScorer.score(ebook_wrong, discworld_ebook_req).breakdown[:auto_select_allowed], wrong_pre_title

      audio_wrong = SearchResult.new(title: wrong_pre_title.sub("EPUB", "M4B"), seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_wrong, discworld_audio_req), wrong_pre_title
      assert_equal false, ReleaseScorer.score(audio_wrong, discworld_audio_req).breakdown[:auto_select_allowed], wrong_pre_title
    end

    [
      "[#1] Terry Pratchett - The Colour of Magic English EPUB",
      "[01] Terry Pratchett - The Colour of Magic English EPUB",
      "[Discworld 01] Terry Pratchett - The Colour of Magic English EPUB",
      "[2024] Terry Pratchett - The Colour of Magic English EPUB",
      "[3 files] Terry Pratchett - The Colour of Magic English EPUB",
      "[2/3] - \"Terry Pratchett - The Colour of Magic English EPUB\""
    ].each do |ok_pre_title|
      ebook_ok = SearchResult.new(title: ok_pre_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(ebook_ok, discworld_ebook_req), ok_pre_title
      assert_equal true, ReleaseScorer.score(ebook_ok, discworld_ebook_req).breakdown[:auto_select_allowed], ok_pre_title

      audio_ok = SearchResult.new(title: ok_pre_title.sub("EPUB", "M4B"), seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(audio_ok, discworld_audio_req), ok_pre_title
      assert_equal true, ReleaseScorer.score(audio_ok, discworld_audio_req).breakdown[:auto_select_allowed], ok_pre_title
    end
  end

  test "allows Usenet file index alongside matching recorded series tag while rejecting conflicting series positions" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    discworld_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    discworld_ebook_req = Request.create!(book: discworld_ebook, user: @user, status: :pending, language: "en")
    discworld_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
    discworld_audio_req = Request.create!(book: discworld_audio, user: @user, status: :pending, language: "en")

    [
      "[2/3] - \"Terry Pratchett - [Discworld 01] - The Colour of Magic English EPUB\"",
      "[1/3] - \"Terry Pratchett - The Colour of Magic (Discworld 01) English EPUB\"",
      "[2/3] - 'Terry Pratchett - [Discworld 01] - The Colour of Magic English EPUB'",
      "[2/3] - \u201cTerry Pratchett - [Discworld 01] - The Colour of Magic English EPUB\u201d",
      "[1/3] - \"Terry Pratchett - The Colour of Magic [Discworld 01] English EPUB\" (retail)",
      "[2024-03-15] Terry Pratchett - [Discworld 01] - The Colour of Magic English EPUB"
    ].each do |ok_title|
      ebook_res = SearchResult.new(title: ok_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(ebook_res, discworld_ebook_req), "ebook #{ok_title}"
      assert_equal true, ReleaseScorer.score(ebook_res, discworld_ebook_req).breakdown[:auto_select_allowed], "ebook #{ok_title}"

      audio_title = ok_title.sub("EPUB", "M4B")
      audio_res = SearchResult.new(title: audio_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(audio_res, discworld_audio_req), "audio #{audio_title}"
      assert_equal true, ReleaseScorer.score(audio_res, discworld_audio_req).breakdown[:auto_select_allowed], "audio #{audio_title}"
    end

    [
      "[2/3] - \"Terry Pratchett - [Discworld 02] - The Colour of Magic English EPUB\"",
      "[1/3] - \"Terry Pratchett - The Colour of Magic (Discworld 02) English EPUB\"",
      "[2/3] - \"[#2] Terry Pratchett - [Discworld 01] - The Colour of Magic English EPUB\""
    ].each do |bad_title|
      ebook_res = SearchResult.new(title: bad_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_res, discworld_ebook_req), "ebook #{bad_title}"
      assert_equal false, ReleaseScorer.score(ebook_res, discworld_ebook_req).breakdown[:auto_select_allowed], "ebook #{bad_title}"

      audio_title = bad_title.sub("EPUB", "M4B")
      audio_res = SearchResult.new(title: audio_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_res, discworld_audio_req), "audio #{audio_title}"
      assert_equal false, ReleaseScorer.score(audio_res, discworld_audio_req).breakdown[:auto_select_allowed], "audio #{audio_title}"
    end
  end

  test "rejects repeated-unit and plus-list compact collection scene groups while preserving numbered groups" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    discworld_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    discworld_ebook_req = Request.create!(book: discworld_ebook, user: @user, status: :pending, language: "en")
    discworld_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
    discworld_audio_req = Request.create!(book: discworld_audio, user: @user, status: :pending, language: "en")

    %w[
      Book1andBook2 BookOneAndBookTwo Vol1andVol2 Books1Plus2
      Book1PlusBook2 Part1AndPart2 Tome1EtTome2
      BookIandBookII VolIandVolII PartIandPartII Bk1AndBk2
      BkIAndBkII PtIAndPtII BookIandBookIIIllustrated
    ].each do |col_label|
      ebook_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{col_label}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_res, discworld_ebook_req), "ebook #{col_label}"
      assert_equal false, ReleaseScorer.score(ebook_res, discworld_ebook_req).breakdown[:auto_select_allowed], "ebook #{col_label}"

      audio_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{col_label}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_res, discworld_audio_req), "audio #{col_label}"
      assert_equal false, ReleaseScorer.score(audio_res, discworld_audio_req).breakdown[:auto_select_allowed], "audio #{col_label}"
    end

    %w[NODE1 SAGA2 PTV BKV].each do |ok_group|
      ebook_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_group}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(ebook_res, discworld_ebook_req), "ebook #{ok_group}"
      assert_equal true, ReleaseScorer.score(ebook_res, discworld_ebook_req).breakdown[:auto_select_allowed], "ebook #{ok_group}"

      audio_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{ok_group}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(audio_res, discworld_audio_req), "audio #{ok_group}"
      assert_equal true, ReleaseScorer.score(audio_res, discworld_audio_req).breakdown[:auto_select_allowed], "audio #{ok_group}"
    end
  end

  test "rejects resolution-qualified CBR comic labels on audiobooks and accepts mixed-separator interior CBR audio" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    discworld_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    discworld_ebook_req = Request.create!(book: discworld_ebook, user: @user, status: :pending, language: "en")
    discworld_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
    discworld_audio_req = Request.create!(book: discworld_audio, user: @user, status: :pending, language: "en")
    discworld_comic = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :comicbook)
    discworld_comic_req = Request.create!(book: discworld_comic, user: @user, status: :pending, language: "en")

    %w[
      CBR300dpi CBR600dpi CBRFullColor300dpi CBRColor CBRGrayscale CBR300ppi
      CBRScan1920px CBRScanJPEG CBR1920px CBR1400x2100 CBRWebp RetailCBRScanCustom
    ].each do |comic_label|
      title = "Terry Pratchett - The Colour of Magic English retail-#{comic_label}-xpost.zip"
      audio_res = SearchResult.new(title: title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_res, discworld_audio_req), "audio #{comic_label}"
      assert_equal false, ReleaseScorer.score(audio_res, discworld_audio_req).breakdown[:auto_select_allowed], "audio #{comic_label}"

      ebook_res = SearchResult.new(title: title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_res, discworld_ebook_req), "ebook #{comic_label}"
      assert_equal false, ReleaseScorer.score(ebook_res, discworld_ebook_req).breakdown[:auto_select_allowed], "ebook #{comic_label}"

      comic_res = SearchResult.new(title: title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(comic_res, discworld_comic_req), "comic #{comic_label}"
      assert_equal true, ReleaseScorer.score(comic_res, discworld_comic_req).breakdown[:auto_select_allowed], "comic #{comic_label}"
    end

    %w[CBR128kbps CBR128].each do |audio_cbr_label|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English retail-#{audio_cbr_label}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld_audio_req), audio_cbr_label
      assert_equal true, ReleaseScorer.score(res, discworld_audio_req).breakdown[:auto_select_allowed], audio_cbr_label
    end

    [
      "Terry Pratchett - The Colour of Magic English M4B.CBR 128kbps.m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR-128kbps.m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR_64kbps.m4b",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR [Unabridged].m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR [128kbps].m4b",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR-NODE [Unabridged].m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR-128.m4b",
      "Terry Pratchett - The Colour of Magic English M4B.128.CBR-NODE.zip",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR.Unabridged",
      "Terry Pratchett - The Colour of Magic English MP3.128kbps.CBR.Retail",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR-[Unabridged].m4b",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR-(Unabridged).m4b",
      "Terry Pratchett - The Colour of Magic English M4B [128kbps].CBR.m4b",
      "Terry Pratchett - The Colour of Magic English M4B [128].CBR.m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR [128].m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR-(128).m4b",
      "Terry Pratchett - The Colour of Magic English M4B [128kbps.CBR].m4b",
      "Terry Pratchett - The Colour of Magic English M4B (128kbps.CBR).m4b",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR_Unabridged",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR Retail"
    ].each do |valid_cbr_audio|
      res = SearchResult.new(title: valid_cbr_audio, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld_audio_req), valid_cbr_audio
      assert_equal true, ReleaseScorer.score(res, discworld_audio_req).breakdown[:auto_select_allowed], valid_cbr_audio
    end

    [
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.cbr",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.cbr [Unabridged]",
      "Terry Pratchett - The Colour of Magic English M4B.m4b 128kbps.cbr",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR-Book1andBook2.zip",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR-CBR300dpi.zip",
      "Terry Pratchett - The Colour of Magic English M4B [128kbps].cbr",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR.Trilogy",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR.cbz",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR.cbr",
      "Terry Pratchett - The Colour of Magic English M4B [128kbps.cbr]",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR_Trilogy"
    ].each do |bad_cbr_audio|
      res = SearchResult.new(title: bad_cbr_audio, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, discworld_audio_req), bad_cbr_audio
      assert_equal false, ReleaseScorer.score(res, discworld_audio_req).breakdown[:auto_select_allowed], bad_cbr_audio
    end
  end

  test "rejects edition-qualified conflicting volume and compact recorded-series scene groups while preserving matching controls" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    discworld_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    discworld_ebook_req = Request.create!(book: discworld_ebook, user: @user, status: :pending, language: "en")
    discworld_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
    discworld_audio_req = Request.create!(book: discworld_audio, user: @user, status: :pending, language: "en")

    %w[
      Book2Illustrated Book2Revised Book2RevisedAndExpanded Bk2Illustrated Vol2Anniversary
      RevisedBook2 IllustratedVol2 ExpandedBook2 RevisedAndExpandedBook2
      BkII PtII BkIIIllustrated BkIIofIII
      Book2Part1 Vol2Part1 Vol1Vol2 Book1Book2 BookIIPartI Book2English
      Book2EN Vol2EN Ch01Pt01 Ch1Ch2 Ch1Part1 Ch2Pt1 Book2PartA Book2PartB Book2PartAandPartB
      Book2PartAandB Ch1PtAandB Ch01a Ch01b Part1A Part1B PartAandB BookIPartAandB
      Book2VF Book2VFF Book2SWE Book2FIN Book2DAN Book2NOR Book2HUN
      BookIIEN BkIIEN BookIIVF BkIIVF BookIIFirstEdition BookTwoFirstEdition
      Discworld02 DiscworldBook2 Discworld02Illustrated Discworld1to3
      DiscworldChapter1 DiscworldTrack1 DiscworldEpisode1 DiscworldCh1of5
      Discworld0002 DiscworldBk0002 Discworld0002English DiscworldT0002
      Discworld01to02Reissue Discworld01to02OCR Discworld01to02NewEdition
      Discworld01Ch01a Discworld01Part1A DiscworldItoIIReissue DiscworldOneToTwoReissue
      DiscworldIPart1A DiscworldICh01a
      DiscworldIIEN DiscworldTwoEN DiscworldBookIIEN DiscworldSEVEN
      DiscworldBkV DiscworldBkX DiscworldBkVEnglish
      DiscworldIIReissue DiscworldIIOCR DiscworldIINewEdition DiscworldII1stEdition DiscworldTwoReissue
      DiscworldIIenglish DiscworldIIretail DiscworldIIillustrated DiscworldIIREISSUE DiscworldIIreissue DiscworldIIILLUSTRATED
      DiscworldV02 DiscworldV01toV02 DiscworldV01andV02 DiscworldV01toV02Retail Discworld01toV02
      Discworld01RetailPart2 Discworld01ENtoV02 Discworld012024Part2 Discworld01EN2024Part2
      Discworld01ENGLISHPART2 Discworld01ENGLISHTOV02 Discworld01FRENCHPART2 Discworld01DELUXEPART2
      Discworld01FRandV02 Discworld01ITandV02 Discworld01FRAND02 Discworld01ITAND02
      Discworld01FrAndV02 Discworld01frandV02 Discworld01itAND02 Discworld01frPart2
      Discworld01FrEditionPart2 Discworld01frEditionToV02 Discworld01FrAACPart2 Discworld01ItAnniversaryPart2
      Discworld01frv2Part2 Discworld01frv2ToV02 Discworld01frrev2Part2 Discworld01frhqPart2
      Discworld01r2Part2 Discworld01R2ToV02
      Discworld1stEdition01To02 Discworld01Retail1of3
      Discworld2024Part2 Discworld2024ToV02 DiscworldRetailPart2 DiscworldENPart2
      Discworld01FrRetailPart2 Discworld01Fr2024Part2
      DiscworldIIen DiscworldTwoen DiscworldIIenRetail DiscworldTwoenRetail DiscworldIIfr2024
      DiscworldIIenhq DiscworldTwoenuk
      DiscworldIIEN2024toV03 DiscworldIVRETAILPART2
      DiscworldVol022024 Discworld022024 DiscworldVol021999
      DiscworldVol022024English Discworld022024Retail DiscworldVol029999
      DiscworldIV2024Retail DiscworldIV2024English DiscworldII2024Retail DiscworldII2024EN
      DiscworldIIpart2Retail DiscworldIIpart2Reissue DiscworldIIpartTwoReissue
      DiscworldBkIIReissue DiscworldVolIIReissue DiscworldBkVReissue DiscworldBkTwoReissue DiscworldVolumeTwoReissue
      Discworld01PartTwoReissue Discworld01PtTwoReissue Discworld01ChIIReissue
      Discworld01of02Reissue Discworld01of02OCR Discworld01PartAReissue Discworld01PtBReissue Discworld01DiscAReissue
      DiscworldBkII DiscworldBkIandBkII DiscworldBk2Pt1 DiscworldBook1Part1
      Discworld02Disk1 Discworld02File1
      DiscworldT02 DiscworldLivre02 DiscworldBand02 DiscworldTeil02
      Discworld02FirstEdition Discworld02SecondEdition Discworld02UKEdition Discworld02UnfamiliarTag
      Discworld02VF Discworld02VFF Discworld02SWE Discworld02FIN Discworld02DAN Discworld02NOR Discworld02HUN
      Discworld02EN Discworld02ENv2 DiscworldIIv2 DiscworldBkIIv2 DiscworldTwov2
      Discworld02v2 Discworld02Rev2 Discworld02HQ Discworld02English Discworld02Unabr
      Discworld02128kbps HQDiscworld02 EnglishDiscworld02
      RetailDiscworld02 AnnotatedDiscworld01 Discworld01Abridged
      DiscworldBook1Summary
    ].each do |bad_group|
      ebook_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{bad_group}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_res, discworld_ebook_req), "ebook #{bad_group}"
      assert_equal false, ReleaseScorer.score(ebook_res, discworld_ebook_req).breakdown[:auto_select_allowed], "ebook #{bad_group}"

      audio_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_group}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_res, discworld_audio_req), "audio #{bad_group}"
      assert_equal false, ReleaseScorer.score(audio_res, discworld_audio_req).breakdown[:auto_select_allowed], "audio #{bad_group}"
    end

    %w[
      Discworld01 DiscworldBook1 DiscworldBook1Illustrated RetailDiscworld01
      DiscworldBk01 DiscworldBk1 DiscworldBkOne DiscworldIllustrated DiscworldILLUSTRATED DiscworldVIP
      DiscworldVIDEO DiscworldCLASSIC DiscworldLIMITED DiscworldVINTAGE DiscworldVenus DiscworldVitus
      DiscworldV01 DiscworldV1 Discworldv01 Discworld01V02 Discworld01ENv2 Discworld01ENv02
      Discworld012024 Discworld012024Retail Discworld01EN2024 Discworld01EN2024Retail DiscworldOneEN2024
      Discworld01r2 Discworld01R2
      DiscworldIV02 DiscworldIv02 DiscworldIV02Retail
      Discworld0001 Discworld0001English DiscworldIEN DiscworldOneEN DiscworldBookIEN
      DiscworldT01 DiscworldLivre01 DiscworldBand01 DiscworldTeil01
      Discworld01FirstEdition Discworld01UKEdition Discworld01VF
      Discworld01EN DiscworldIv2 Discworld01v2 Discworld01English Discworld01HQ
      Discworld2024 DiscworldNov NODE1 BKV PTV CHIX
    ].each do |ok_group|
      ebook_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_group}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(ebook_res, discworld_ebook_req), "ebook #{ok_group}"
      assert_equal true, ReleaseScorer.score(ebook_res, discworld_ebook_req).breakdown[:auto_select_allowed], "ebook #{ok_group}"

      audio_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{ok_group}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(audio_res, discworld_audio_req), "audio #{ok_group}"
      assert_equal true, ReleaseScorer.score(audio_res, discworld_audio_req).breakdown[:auto_select_allowed], "audio #{ok_group}"
    end

    %w[
      Discworld01Unabr Discworld01128kbps Discworld0164kbps Discworld0196kbps
      Discworld0164kbpsRetail Discworld0196kbpsv2 Discworld01128kbpsEN
      Discworld01MP3128kbps Discworld01MP364kbps
      Discworld01EN128kbps Discworld01EN128kbpsRetail Discworld01EN448kbps Discworld01EN448kbpsRetail
      Discworld01EN2304kbps Discworld01EN3072kbpsRetail
      Discworld01EN128k Discworld01EN128kRetail Discworld01EN192kRetail
      Discworld01EN384k Discworld01EN384kretail Discworld01EN448k Discworld01EN512k
      Discworld01EN384k2024 Discworld01en384k2024 Discworld01en384k Discworld01En512K Discworld01en128khq
      Discworld01EN1411k Discworld01EN1536k Discworld01EN2304k
      Discworld01EN128khq Discworld01EN128khd
      Discworld01EN128kretail Discworld01EN128kunabridged Discworld01EN128kenglish Discworld01EN128kproper
      Discworld01128kEN Discworld01128kfr Discworld128kEN Discworld128kfr Discworld128kfr2024
      Discworld128ken2024 Discworld128kde2024 Discworld128ken2024Retail Discworld128kbpsen2024
      Discworld1411ken2024 Discworld1536kde2024 Discworld2304ken2024Retail Discworld3072kbpsen2024
      Discworld0144100Hzen2024 Discworld0148000Hzde2024 Discworld011411ken2024 Discworld01128kde2024
      Discworld0144100Hz Discworld44100Hz
      Discworld01r2128k Discworld012024128k Discworld128kbg Discworld1536k
      Discworld128kv2 Discworld01384kbpsEN
      Discworld01MP320kbps Discworld01FLAC24bit96kHz Discworld01CDRIP
      Discworld64kbps Discworld128kbps Discworld448kbps
      Discworld128kbpsEN Discworld128kbpsRetail Discworld448kbpsEN Discworld448kbpsRetail
      Discworld16bit44100Hz Discworld24bit96kHz Discworld116bit44100Hz Discworld124bit96kHz
      Discworld44kHz Discworld88kHz Discworld48kHz Discworld96kHz Discworld192kHz
      Discworld164kbps Discworld144kHz
      DiscworldFirstEdition01 Discworld1stEdition01 Discworld2ndEdition01 DiscworldRetail01
      Discworld2ndEdition Discworld1stEdition Discworld2ndEd01 DiscworldFirstEditionVol01 DiscworldRetailVol01
      Discworld2ndCollectorsEdition01 Discworld2ndRevisedAndUpdated01 Discworld2ndEdVol01 Discworld2ndedvol01
      Discworld2024Edition01 Discworld2024Retail01 Discworld128kbps01 Discworld44kHz01 Discworld24bit96kHz01
      Discworld20241stEdition01 Discworld2024128kbps01 Discworld2024128kbps Discworld128kbps2024
      Discworld2ndAnniversayEdition01 Discworld2ndAnniversary01 DiscworldAnniversayEdition01 DiscworldAnniversaryEdition01
      Discworld2ndReprint01 Discworld2ndReissue01
      Discworld128kbps012024 Discworld128kbps20241stEd01 Discworld24bit96kHz012024 Discworld128kbps20241stEd
      Discworld202424bit96kHz64kbps01 Discworld202424bit96kHz64kbps
      DiscworldENFLAC01 DiscworldENM4B01 DiscworldENMP301 DiscworldENRETAIL01 DiscworldENFLAC DiscworldDEPOSIT
      DiscworldITAAC01 DiscworldDEUNABRIDGED01 DiscworldenFLAC01 DiscworldFRE01 DiscworldITA01
      ENDiscworld01 RetailENDiscworld01 ENRetailDiscworld01 ENFLACDiscworld01 ENDiscworld ENDGAME
      DiscworldPTVol01 DiscworldPTBook01 DiscworldPTRetail01
      DiscworldPTSpecial01 DiscworldPTStereo01 DiscworldVFI DiscworldVFI01
      DiscworldDEFINITIVE01 DiscworldDefinitive01 DiscworldSIXTHEDITION01 DiscworldSixthEdition01
      DiscworldIILLUSTRATED DiscworldIITALIAN DiscworldBOOKIILLUSTRATED DiscworldBOOKIITALIAN
      DiscworldSIXTHEN01 DiscworldVIDEO DiscworldVINTAGE DiscworldIVORY FILED PARTICLE VOLCANO
      DiscworldDutch01 DiscworldDUTCH01 DiscworldCollectors01 DiscworldAudiobooks01 DiscworldEditions01
      DiscworldFRI DiscworldFRONE DiscworldENONE DiscworldFRIVOLOUS DiscworldDEVICE DiscworldDIVINE DiscworldENVIED DiscworldSURVIVE DiscworldTOXIC DiscworldDEVIL DiscworldFRONT
      DiscworldVIETNAMESE01 DiscworldVIE01 DiscworldVIETNAMESE RETAILFILED RETAILVOL128KBPSENGLISH
      Discworld01Retail Discworld01Illustrated Discworld01RevisedAndUpdated Discworld01AndIllustrated Discworld01AndRetail Discworld01AndRevisedAndUpdated Discworld01AndSecondEdition
      Discworld01Android Discworld01android Discworld01ANDROID Discworld01WithIllustrations Discworld01WithIllustrationsEN Discworld01WithIllustrationsHQ
      Discworld01WITHILLUSTRATIONS Discworld01WITHILLUSTRATIONSEN Discworld01WITHILLUSTRATIONSHQ Discworld01WithIllustrated Discworld01WithRetail Discworld01Without
      Booking Bookish Volition BookVault bookvault mybookvault thebookvault retailbookvault MyBookVault TheBookVault BookVibe bookvibe BOOKVIBE DiscworldVolIvory DiscworldIvory DiscworldVideo DiscworldVintage DiscworldVandal Discworld01TheColourOfMagic DiscworldVolITheColourOfMagic DiscworldVol01TheColourOfMagic DiscworldBook1TheColourOfMagic revolver involved scrapbooking provolone
      discworldoneandretail discworldoneandillustrated discworldvandretail discworldvandillustrated discworldbookfourthedition discworldbooksixthedition discworldbooksecondedition
      AndIllustrated WithIllustrations booksixthedition bookfourthedition bookink discworld01fourthedition
      BookIllustrations bookillustrations bookishclub BookishClub DiscworldImportant DiscworldIVory DiscworldVIdeo Discworldfourthedition Discworldsixthedition Discworldtender DiscworldinEnglish
      REVOLVER REVOLVERS INVOLVED INVOLVING INVOLVEMENT DEVOLVING PROVOLONE NONVOLITIONAL SCRAPBOOKING DISCWORLDVIDEO DISCWORLDBOOKVIDEO DISCWORD
      SCRAPBOOKING2024 INVOLVED2024 PROVOLONE2024 REVOLVERRETAIL REVOLVING2024 INVOLVEMENTRETAIL
    ].each do |audio_ok_group|
      audio_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{audio_ok_group}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(audio_res, discworld_audio_req), "audio #{audio_ok_group}"
      assert_equal true, ReleaseScorer.score(audio_res, discworld_audio_req).breakdown[:auto_select_allowed], "audio #{audio_ok_group}"
    end

    %w[
      Discworld02MP3128kbps Discworld02MP364kbps Discworld02MP324kbps
      Discworld0264kbps Discworld0296kbps
      Discworld02128kbpsEN Discworld02192kbpsEN
      Discworld02384kbpsEN Discworld02512kbps DiscworldVol02384kbps
      Discworld01128kbpsPart2 Discworld01128kbpsTo02 Discworld01128kPart2
      Discworld01EN1536kPart2 Discworld01EN1411kToV02 Discworld011536kPart2 Discworld011411kTo02
      Discworld216bit44100Hz Discworld224bit96kHz Discworld264kbps Discworld244kHz
      Discworld01Part244kHz Discworld01Vol288kHz Discworld01Disc244kHz Discworld01Part299kHz
      Discworld1stEdition02 DiscworldFirstEdition02 DiscworldRetail02 Discworld2ndEdition02
      Discworld1stEd02 DiscworldFirstEditionVol02 DiscworldRetailVol02 DiscworldIT02
      Discworld2ndCollectorsEdition02 Discworld2ndRevisedAndUpdated02 Discworld1stedvol02 Discworld1stedbook02
      Discworld2024Edition02 Discworld2024Retail02 Discworld128kbps02 Discworld44kHz02 Discworld24bit96kHz02
      Discworld20241stEdition02 Discworld2024128kbps02
      Discworld2ndAnniversayEdition02 Discworld2ndAnniversary02 DiscworldAnniversayEdition02 DiscworldAnniversaryEdition02
      Discworld2ndReprint02 Discworld2ndReissue02
      Discworld128kbps022024 Discworld128kbps20241stEd02 Discworld24bit96kHz022024 Discworld128kbps22024
      Discworld202424bit96kHz64kbps02
      DiscworldENFLAC02 DiscworldENM4B02 DiscworldENMP302 DiscworldENRETAIL02 DiscworldITFLAC02 DiscworldENVOL02
      DiscworldITAAC02 DiscworldDEUNABRIDGED02 DiscworldenFLAC02 DiscworldFRE02 DiscworldITA02
      ENDiscworld02 RetailENDiscworld02 ENRetailDiscworld02 ENFLACDiscworld02 ENDISCWORLD02 enDiscworld02
      DiscworldPTVol02 DiscworldPTBook02 DiscworldPTRetail02 DiscworldPt2 DiscworldPtA
      DiscworldPTSpecial02 DiscworldPTStereo02 DiscworldPts1to2 DiscworldVFII DiscworldVFIIRETAIL
      DiscworldVFII1stEdition DiscworldVFII2ndEdition DiscworldVFII2024 DiscworldVFII128kbps DiscworldVFIIEN
      DiscworldBOOKTWONEWEDITION DiscworldBookTwoNewEdition DiscworldTWONEWEDITION DiscworldTWOBOOKS
      DiscworldTwoTheLightFantastic DiscworldSixTheLightFantastic DiscworldSIXTHELIGHTFANTASTIC
      DiscworldBOOKIINEWEDITION DiscworldVFIINEWEDITION DiscworldIINEWEDITION
      DiscworldBOOKIIIEQUALRITES DiscworldBOOKIILARGEPRINT DiscworldIITHELIGHTFANTASTIC DiscworldVFIILARGEPRINT
      DiscworldIIILLUSTRATED DiscworldBOOKIIILLUSTRATED
      DiscworldSIXTHEN02 DiscworldSIXTHFR02 DiscworldSIXTHDE02
      DiscworldFRIITHELIGHTFANTASTIC DiscworldFRIIIEQUALRITES DiscworldFRIILARGEPRINT DiscworldSIXTHFRIITHELIGHTFANTASTIC
      Discworld01TOIVMORT Discworld01ANDVIWYRDSISTERS Discworld01TOIVLARGEPRINT
      Discworld01TOVSOURCERY Discworld01THRUVSOURCERY Discworld01ANDVFINAL Discworld01TOXMOVINGPICTURES
      Discworld01toivMort Discworld01tovSourcery Discworld01andiiTheLight discworld01toivmort discworld01toiiiequalrites discworld01toxxiJingo discworld01throughxxv
      Discworld01ToIvMort Discworld01ToXxiJingo Discworld01ToIv DiscworldVolIvMort DiscworldVolIiTheLightFantastic DiscworldIvMort DiscworldIiTheLightFantastic DiscworldivMort DiscworldiiTheLightFantastic
      DiscworldivMORT DiscworldiiTHELIGHTFANTASTIC DiscworldvSOURCERY
      DiscworldIVmort DiscworldIIthelightfantastic DiscworldIIIllustrated DiscworldxxiJingo DiscworldxxiJINGO DiscworldxxJingo
      Discworldtwothelightfantastic Discworldfourmort
      chapteroneintroduction chapteronethebeginning parttwothejourney
      AndOtherBooks AndOtherNovellas AndMoreTales AndMoreNovels Discworld01OtherBooks
      discworld01tovsourcery discworld01throughvsourcery discworld01toxmovingpictures
      discworld01tofourmort discworld01throughfivesourcery discworld01totwothelight
      discworldbookfourmort discworldvolfourmort discworldbookfivesourcery
      booksixwyrdsisters volsixwyrdsisters bookfourmort volfourmort bookvsourcery bookxmovingpictures
      chapteroneintroduction chapteronethebeginning parttwothejourney
      AndOtherStories andotherstories ANDOTHERSTORIES Discworld01OtherStories Discworld01OtherStoriesRetail
      AndOtherBooks AndOtherNovellas AndMoreTales AndMoreNovels Discworld01OtherBooks
      discworldvandotherstories discworldvandmort DiscworldvAndMort DiscworldVAndMort
      Discworld01AndTheLightFantastic Discworld01AndWyrdSisters Discworld01AndMort Discworld01Andmort Discworld01andmort Discworld01ANDMORT Discworld01PlusMort Discworld01RetailAndMort DiscworldIAndMort DiscworldOneAndMort
      DiscworldiAndOtherStories discworldiandmort discworldiandii discworlditoiv discworldithroughxxvi discworldonetotwentyone
      discworldvthroughvi discworldvthruvi discworldvthroughx discworldoneandotherstories discworldoneandmort
      discworldvolvsourcery discworldbookvsourcery discworldbookxmovingpictures DiscworldBookXMovingPictures DISCWORLDBOOKXMOVINGPICTURES
      Discworld01WithMort Discworld01WithWyrdSisters Discworld01WithOtherStories Discworld01With02
      Discworld01WithBookOfStories Discworld01AndBookOfShadows Discworld01WithBookWyrdSisters Discworld01WithIllustrationsAndMort Dune1WITHILLUSTRATIONSANDMORT
      discworldvoliiTheLightFantastic discworldvoliithelightfantastic discworldbookivmort DiscworldVoliiTheLightFantastic
      DiscworldVIETNAMESE02 DiscworldVIE02
      BOOKVSOURCERY DiscworldBOOKVSOURCERY BOOKVLARGEPRINT DiscworldBOOKVLARGEPRINT BOOKILARGEPRINT
      BOOKVFINAL BOOKVIEric DiscworldBOOKVFINAL DiscworldBookVIEnglish DiscworldBOOKVIENGLISH DiscworldBookVIEdition DiscworldBOOKVFRENCH
      RETAILBOOKVSOURCERY RETAILBOOKIILARGEPRINT 128KBPSBOOKVSOURCERY BOOKVSOURCERYRETAIL
      DISCWORLDBOOKVSOURCERY DISCWORLDBOOKIIIEQUALRITES DISCWORLDBOOKIILARGEPRINT DISCWORLDVOLUMEVSOURCERY DISCWORLDVOLIIIEQUALRITES
      DISCWORLDBKVSOURCERY DISCWORLDTOMOIILARGEPRINT DISCWORLDVOLVSOURCERY DISCWORLDVOLIVMORT DISCWORLDVOLVIWYRDSISTERS
      DiscworldBKVSOURCERY DiscworldTOMOIILARGEPRINT DiscworldVOLVSOURCERY DiscworldVOLIVMORT DiscworldVOLVIWYRDSISTERS
      DiscworldIVMORT DiscworldVIWYRDSISTERS
      BookIINewEdition PartIINewEdition BookTwoTheLightFantastic BOOKIIIEQUALRITES BOOKIILARGEPRINT
      DiscworldDEFINITIVE02 DiscworldSIXTHEDITION02 DiscworldFOURTHEDITION02 DiscworldEIGHTHEDITION02 DiscworldTENTHEDITION02 DiscworldFOURTEENTHEDITION02
      DiscworldDutch02 DiscworldDutchCh01 DiscworldDutCh01 DiscworldCollectors02 DiscworldAudiobooks02 DiscworldEditions02
      DiscworldFRII DiscworldFRTWO DiscworldFRITOII DiscworldFRONEANDTWO DiscworldFRIPART2
      Discworld01Part2320kHz Discworld01Part2999kHz Discworld01Vol2999kHz Discworld01Disc2999kHz
      Discworld01Part299kbps Discworld01Part2123kbps
      Discworld01EN384k2024Part2 Discworld01EN128k2024ToV02 Discworld01EN1411k2024Part2 Discworld01128k2024ToV02
      Discworld01en384k2024Part2 Discworld01en384kPart2 Discworld01en128 Discworld02en384k
      DiscworldIIen384k DiscworldTwoen384k DiscworldIIde1411k DiscworldTwode128k
      DiscworldIIenm4b DiscworldTwoenmp3
      Discworld01fr384kPart2
      DiscworldIIEN1536kbpsPart2 Discworld01EN128
      Discworld02128kEN Discworld02192kEN Discworld02128kFR Discworld02128kv2 Discworld02128kretail
      Discworld02128kfr Discworld02128ken Discworld02128kfrRetail DiscworldII128kfr
      DiscworldII128kbg DiscworldII128kbgRetail DiscworldII2024fr DiscworldIIMP3fr DiscworldIIM4Bfr
      Discworld128kfr2024Part2 Discworld128kfr2024ToV02 Discworld128kbpsfr2024Part2 Discworld128kbpsfr2024ToV02
      Discworld128ken2024Part2 Discworld128kde2024ToV02 Discworld128kbpsen2024Part2 Discworld128ken02
      Discworld1411ken2024Part2 Discworld1536kde2024ToV02 Discworld3072kbpsen02
      Discworld01Part264kbps Discworld01Vol264kbps Discworld2024Part296kbps
      Discworld01Part216bit Discworld01Vol224bit Discworld01Part216bit44100Hz Discworld01Part224bit96kHz
      Discworld0244100Hz Discworld01Part0244100Hz Discworld44100HzPart2
      Discworld0244100Hzen2024 Discworld0144100Hzen2024Part2 Discworld01128kde2024To02 Discworld01128kde02
      Discworld2024Part02128k Discworld2024Vol02128k Discworld01RetailBook02128k Discworld01Part02128kfr
      Discworld01To02128kbpsMP3fr Discworld01To02128kbpsfr Discworld2024To02128kbps
      Discworld01r2128kPart2 Discworld01R2128kToV02 Discworld012024128kPart2 Discworld012024128kToV02
      Discworld1536kPart2 Discworld022024128k
      Discworld01128kfrPart2 Discworld01128kfrToV02 Discworld01128kitPart2
      DiscworldIIunabridged Discworld01DiscAandBReissue
      Discworld02EN128kbps Discworld02EN128k Discworld02EN384k Discworld02EN2304kbps Discworld02MP320kbps Discworld02FLAC24bit96kHz
    ].each do |audio_bad_group|
      audio_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{audio_bad_group}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_res, discworld_audio_req), "audio #{audio_bad_group}"
      assert_equal false, ReleaseScorer.score(audio_res, discworld_audio_req).breakdown[:auto_select_allowed], "audio #{audio_bad_group}"
    end

    prov_payload = { "series" => { "name" => "Discworld" } }
    [ nil, "1" ].each do |pos_val|
      [ :ebook, :audiobook ].each do |btype|
        fmt = btype == :ebook ? "EPUB" : "M4B"
        prov_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: nil, series_position: pos_val, book_type: btype)
        prov_req = Request.create!(book: prov_book, user: @user, status: :pending, language: "en")
        bad_prov = SearchResult.new(
          title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English #{fmt}-Discworld02-xpost.zip",
          seeders: 25,
          provider_payload: prov_payload
        )
        assert_equal true, ReleaseScorer.extra_title_words?(bad_prov, prov_req), "provider #{btype} pos=#{pos_val}"
        assert_equal false, ReleaseScorer.score(bad_prov, prov_req).breakdown[:auto_select_allowed], "provider #{btype} pos=#{pos_val}"

        ok_prov = SearchResult.new(
          title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English #{fmt}-Discworld01-xpost.zip",
          seeders: 25,
          provider_payload: prov_payload
        )
        assert_equal false, ReleaseScorer.extra_title_words?(ok_prov, prov_req), "provider ok #{btype} pos=#{pos_val}"
        assert_equal true, ReleaseScorer.score(ok_prov, prov_req).breakdown[:auto_select_allowed], "provider ok #{btype} pos=#{pos_val}"

        %w[
          Discworld0002 DiscworldIIEN DiscworldBkV DiscworldIIReissue
          DiscworldIIenglish DiscworldIIretail DiscworldIIillustrated DiscworldBkIIReissue
          DiscworldV01toV02 DiscworldII2024EN DiscworldIIpart2Retail
        ].each do |extra_prov_bad|
          bad_extra = SearchResult.new(
            title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English #{fmt}-#{extra_prov_bad}-xpost.zip",
            seeders: 25,
            provider_payload: prov_payload
          )
          assert_equal true, ReleaseScorer.extra_title_words?(bad_extra, prov_req), "provider #{extra_prov_bad} #{btype} pos=#{pos_val}"
          assert_equal false, ReleaseScorer.score(bad_extra, prov_req).breakdown[:auto_select_allowed], "provider #{extra_prov_bad} #{btype} pos=#{pos_val}"
        end
      end
    end

    fjall_ebook = Book.create!(title: "The Ice Princess", author: "Camilla Läckberg", series: "Fjällbacka", series_position: "1", book_type: :ebook)
    fjall_req = Request.create!(book: fjall_ebook, user: @user, status: :pending, language: "en")
    fjall_bad = SearchResult.new(title: "Camilla Läckberg - The Ice Princess English EPUB-Fjallbacka02-xpost.zip", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(fjall_bad, fjall_req)
    assert_equal false, ReleaseScorer.score(fjall_bad, fjall_req).breakdown[:auto_select_allowed]
    fjall_ok = SearchResult.new(title: "Camilla Läckberg - The Ice Princess English EPUB-Fjallbacka01-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(fjall_ok, fjall_req)
    assert_equal true, ReleaseScorer.score(fjall_ok, fjall_req).breakdown[:auto_select_allowed]

    fjall_blank = Book.create!(title: "The Ice Princess", author: "Camilla Läckberg", series: nil, series_position: nil, book_type: :ebook)
    fjall_blank_req = Request.create!(book: fjall_blank, user: @user, status: :pending, language: "en")
    fjall_prov = { "series" => { "name" => "Fjällbacka" } }
    fjall_prov_bad = SearchResult.new(
      title: "Camilla Läckberg - [Fjallbacka 01] - The Ice Princess English EPUB-Fjallbacka02-xpost.zip",
      seeders: 25,
      provider_payload: fjall_prov
    )
    assert_equal true, ReleaseScorer.extra_title_words?(fjall_prov_bad, fjall_blank_req)
    assert_equal false, ReleaseScorer.score(fjall_prov_bad, fjall_blank_req).breakdown[:auto_select_allowed]

    no_pos_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: nil, book_type: :ebook)
    no_pos_ebook_req = Request.create!(book: no_pos_ebook, user: @user, status: :pending, language: "en")
    no_pos_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: nil, book_type: :audiobook)
    no_pos_audio_req = Request.create!(book: no_pos_audio, user: @user, status: :pending, language: "en")

    [
      "Terry Pratchett - [Discworld 01] - The Colour of Magic English EPUB-Discworld02-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Discworld 01) English EPUB-Discworld02-xpost.zip"
    ].each do |contra_title|
      ebook_res = SearchResult.new(title: contra_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_res, no_pos_ebook_req), "ebook #{contra_title}"
      assert_equal false, ReleaseScorer.score(ebook_res, no_pos_ebook_req).breakdown[:auto_select_allowed], "ebook #{contra_title}"

      audio_res = SearchResult.new(title: contra_title.sub("EPUB", "M4B"), seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(audio_res, no_pos_audio_req), "audio #{contra_title}"
      assert_equal false, ReleaseScorer.score(audio_res, no_pos_audio_req).breakdown[:auto_select_allowed], "audio #{contra_title}"
    end

    consistent_ebook = SearchResult.new(title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English EPUB-Discworld01-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(consistent_ebook, no_pos_ebook_req)
    assert_equal true, ReleaseScorer.score(consistent_ebook, no_pos_ebook_req).breakdown[:auto_select_allowed]

    consistent_audio = SearchResult.new(title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English M4B-Discworld01-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(consistent_audio, no_pos_audio_req)
    assert_equal true, ReleaseScorer.score(consistent_audio, no_pos_audio_req).breakdown[:auto_select_allowed]

    soul_music = Book.create!(title: "Soul Music", author: "Terry Pratchett", series: "Discworld", series_position: "16", book_type: :ebook)
    soul_music_req = Request.create!(book: soul_music, user: @user, status: :pending, language: "en")
    %w[Discworld16 DiscworldXVI DiscworldSixteen].each do |ok_pos16|
      res = SearchResult.new(title: "Terry Pratchett - Soul Music English EPUB-#{ok_pos16}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, soul_music_req), ok_pos16
      assert_equal true, ReleaseScorer.score(res, soul_music_req).breakdown[:auto_select_allowed], ok_pos16
    end
    %w[
      Discworld17 DiscworldXVII DiscworldSeventeen
      DiscworldBkSeventeenReissue DiscworldSixteenPartTwoReissue
      DiscworldXVItoXVIIReissue DiscworldSixteenToSeventeenOCR
      DiscworldXVICh01a DiscworldSixteenPart1A
    ].each do |bad_pos16|
      res = SearchResult.new(title: "Terry Pratchett - Soul Music English EPUB-#{bad_pos16}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, soul_music_req), bad_pos16
      assert_equal false, ReleaseScorer.score(res, soul_music_req).breakdown[:auto_select_allowed], bad_pos16
    end

    light_fantastic = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    light_fantastic_req = Request.create!(book: light_fantastic, user: @user, status: :pending, language: "en")
    light_fantastic_audio = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :audiobook)
    light_fantastic_audio_req = Request.create!(book: light_fantastic_audio, user: @user, status: :pending, language: "en")
    %w[
      DiscworldIIenglish DiscworldIIretail DiscworldIIillustrated DiscworldIIREISSUE
      DiscworldIIen DiscworldTwoen DiscworldIIenRetail DiscworldTwoenRetail DiscworldIIfr2024
      DiscworldIIenhq DiscworldTwoenuk
      DiscworldV02 DiscworldII2024Retail DiscworldII2024EN DiscworldIIEN2024
      DiscworldVol022024 Discworld022024 DiscworldVol021999
    ].each do |ok_pos2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_pos2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, light_fantastic_req), ok_pos2
      assert_equal true, ReleaseScorer.score(res, light_fantastic_req).breakdown[:auto_select_allowed], ok_pos2
    end
    %w[DiscworldII2024PartTwo DiscworldII2024toV03 DiscworldIIenRetailPart2 DiscworldIIfr2024Part2].each do |bad_pos2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_pos2}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, light_fantastic_req), bad_pos2
      assert_equal false, ReleaseScorer.score(res, light_fantastic_req).breakdown[:auto_select_allowed], bad_pos2
    end
    audio_pos2 = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English M4B-DiscworldIIunabridged-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(audio_pos2, light_fantastic_audio_req)
    assert_equal true, ReleaseScorer.score(audio_pos2, light_fantastic_audio_req).breakdown[:auto_select_allowed]
    %w[
      DiscworldIIen384k DiscworldTwoen384k DiscworldIIde1411k DiscworldTwode128k DiscworldIIEN384k
      DiscworldIIenm4b DiscworldTwoenmp3 Discworld02128kfr Discworld02128ken Discworld02128kfrRetail DiscworldII128kfr
      DiscworldII128kbg DiscworldII128kbgRetail DiscworldII2024fr DiscworldIIMP3fr DiscworldIIM4Bfr
    ].each do |ok_audio_pos2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English M4B-#{ok_audio_pos2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, light_fantastic_audio_req), ok_audio_pos2
      assert_equal true, ReleaseScorer.score(res, light_fantastic_audio_req).breakdown[:auto_select_allowed], ok_audio_pos2
    end

    sourcery = Book.create!(title: "Sourcery", author: "Terry Pratchett", series: "Discworld", series_position: "5", book_type: :ebook)
    sourcery_req = Request.create!(book: sourcery, user: @user, status: :pending, language: "en")
    %w[DiscworldV01 DiscworldV02].each do |bad_pos5|
      [
        "Terry Pratchett - Sourcery English EPUB-#{bad_pos5}",
        "Terry Pratchett - Sourcery English EPUB-#{bad_pos5}-xpost.zip"
      ].each do |title|
        res = SearchResult.new(title: title, seeders: 25)
        assert_equal true, ReleaseScorer.extra_title_words?(res, sourcery_req), title
        assert_equal false, ReleaseScorer.score(res, sourcery_req).breakdown[:auto_select_allowed], title
      end
    end
    bkv_pos5 = SearchResult.new(title: "Terry Pratchett - Sourcery English EPUB-DiscworldBkV-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(bkv_pos5, sourcery_req)
    assert_equal true, ReleaseScorer.score(bkv_pos5, sourcery_req).breakdown[:auto_select_allowed]

    mort = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort_req = Request.create!(book: mort, user: @user, status: :pending, language: "en")
    mort_iv02 = SearchResult.new(title: "Terry Pratchett - Mort English EPUB-DiscworldIV02-xpost.zip", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(mort_iv02, mort_req)
    assert_equal false, ReleaseScorer.score(mort_iv02, mort_req).breakdown[:auto_select_allowed]
    %w[DiscworldIV2024 DiscworldIV2024Retail DiscworldIV2024English DiscworldIVEN2024 DiscworldIVDE2024 DiscworldIVEN2024Retail].each do |mort_ok|
      mort_res = SearchResult.new(title: "Terry Pratchett - Mort English EPUB-#{mort_ok}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(mort_res, mort_req), mort_ok
      assert_equal true, ReleaseScorer.score(mort_res, mort_req).breakdown[:auto_select_allowed], mort_ok
    end
    %w[
      DiscworldIV2024Part2 DiscworldIV2024part2Retail DiscworldIV2024RetailPart2
      DiscworldIV2024RetailtoV05 DiscworldIV2024toV05 DiscworldIV2024andV05
      DiscworldIVEN2024toV05 DiscworldIVEN2024RetailPart2 DiscworldIVRETAILPART2
    ].each do |mort_bad|
      mort_res = SearchResult.new(title: "Terry Pratchett - Mort English EPUB-#{mort_bad}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(mort_res, mort_req), mort_bad
      assert_equal false, ReleaseScorer.score(mort_res, mort_req).breakdown[:auto_select_allowed], mort_bad
    end
    %w[Discworld128kbpsEN Discworld128kbpsRetail Discworld448kbpsEN Discworld448kbpsRetail].each do |unwrap_br_ok|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{unwrap_br_ok}", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld_audio_req), unwrap_br_ok
      assert_equal true, ReleaseScorer.score(res, discworld_audio_req).breakdown[:auto_select_allowed], unwrap_br_ok
    end

    %w[DiscworldV01].each do |unwrap_ok|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{unwrap_ok}", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld_ebook_req), unwrap_ok
      assert_equal true, ReleaseScorer.score(res, discworld_ebook_req).breakdown[:auto_select_allowed], unwrap_ok
    end
    %w[Discworld0164kbpsRetail Discworld0196kbpsv2].each do |unwrap_audio_ok|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{unwrap_audio_ok}", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld_audio_req), unwrap_audio_ok
      assert_equal true, ReleaseScorer.score(res, discworld_audio_req).breakdown[:auto_select_allowed], unwrap_audio_ok
    end

    goosebumps1 = Book.create!(title: "Welcome to Dead House", author: "R. L. Stine", series: "Goosebumps", series_position: "1", book_type: :ebook)
    goosebumps1_req = Request.create!(book: goosebumps1, user: @user, status: :pending, language: "en")
    %w[GoosebumpsBkL GoosebumpsVolL GoosebumpsBkLReissue].each do |bad_gb|
      res = SearchResult.new(title: "R. L. Stine - Welcome to Dead House English EPUB-#{bad_gb}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, goosebumps1_req), bad_gb
      assert_equal false, ReleaseScorer.score(res, goosebumps1_req).breakdown[:auto_select_allowed], bad_gb
    end
    gb_limited = SearchResult.new(title: "R. L. Stine - Welcome to Dead House English EPUB-GoosebumpsBkLimited-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(gb_limited, goosebumps1_req)
    assert_equal true, ReleaseScorer.score(gb_limited, goosebumps1_req).breakdown[:auto_select_allowed]
    gb_cd = SearchResult.new(title: "R. L. Stine - Welcome to Dead House English EPUB-GoosebumpsCD-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(gb_cd, goosebumps1_req)
    assert_equal true, ReleaseScorer.score(gb_cd, goosebumps1_req).breakdown[:auto_select_allowed]
    goosebumps50 = Book.create!(title: "Calling All Creeps", author: "R. L. Stine", series: "Goosebumps", series_position: "50", book_type: :ebook)
    goosebumps50_req = Request.create!(book: goosebumps50, user: @user, status: :pending, language: "en")
    gb50_ok = SearchResult.new(title: "R. L. Stine - Calling All Creeps English EPUB-GoosebumpsBkL-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(gb50_ok, goosebumps50_req)
    assert_equal true, ReleaseScorer.score(gb50_ok, goosebumps50_req).breakdown[:auto_select_allowed]

    noseries_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    noseries_audio_req = Request.create!(book: noseries_audio, user: @user, status: :pending, language: "en")
    %w[Chapter128kEnglish Vol128kbpsEnglish Chapter128kDeluxe].each do |grp|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{grp}-xpost.zip", seeders: 25)
      score = ReleaseScorer.score(res, noseries_audio_req)
      assert_kind_of Integer, score.total, grp
    end
    %w[
      DiscworldPart2of3 DiscworldVol2of3 Discworld01Part2 Discworld01To02
      MP3Discworld01To02 MP3Discworld1of3 Discworld0144100HzTo02
      Camp3of4 Camp3To4 Swamp3of4 Camp03of4 MP3of4
      BookIINewEdition PartIINewEdition BookTwoTheLightFantastic Book2NewEdition BOOKIIIEQUALRITES BOOKIILARGEPRINT
      BOOKVSOURCERY DiscworldBOOKVSOURCERY BOOKVLARGEPRINT BOOKILARGEPRINT
      BOOKVFINAL BOOKVIEric DiscworldBOOKVFINAL DiscworldBOOKVIENGLISH DISCWORLDBOOKVIENGLISH
      Discworld01TOIVMORT Discworld01ANDVIWYRDSISTERS Discworld01TOIVLARGEPRINT
      Discworld01TOVSOURCERY Discworld01THRUVSOURCERY Discworld01ANDVFINAL Discworld01TOXMOVINGPICTURES
      Discworld01toivMort Discworld01tovSourcery Discworld01andiiTheLight discworld01throughiv discworld01toii discworld01andv discworld01toivmort discworld01toxxiJingo discworld01throughxxv discworld01toxxJingo discworld01throughxx
      Discworld01ToIvMort Discworld01ToXxiJingo DiscworldVolIvMort DiscworldVolIiTheLightFantastic
      Discworld01AndTheLightFantastic Discworld01AndWyrdSisters Discworld01AndMort Discworld01Andmort Discworld01PlusMort
      Discworld01WithMort Discworld01WithWyrdSisters Discworld01WithOtherStories Discworld01With02
      Discworld01WithBookOfStories Discworld01AndBookOfShadows Discworld01WithBookWyrdSisters
      DiscworldIAndMort DiscworldOneAndMort DiscworldIAndII DiscworldIThroughIV DiscworldOneToFour discworldonetofour discworldithroughiv
      DiscworldiAndOtherStories discworldiandmort discworldiandii discworlditoiv discworldithroughxxvi discworldithroughxxv discworldonetotwentyone discworldonetotwenty
      discworldvthroughvi discworldvthruvi discworldvthroughx discworldoneandotherstories discworldoneandmort
      discworld01tovsourcery discworld01throughvsourcery discworld01toxmovingpictures
      discworld01tofourmort discworld01throughfivesourcery discworld01totwothelight
      discworldbookfourmort discworldvolfourmort discworldbookfivesourcery
      booksixwyrdsisters volsixwyrdsisters bookfourmort volfourmort bookvsourcery bookxmovingpictures
      chapteroneintroduction chapteronethebeginning parttwothejourney
      AndOtherStories andotherstories ANDOTHERSTORIES Discworld01OtherStories Discworld01OtherStoriesRetail
      AndOtherBooks AndOtherNovellas AndMoreTales AndMoreNovels Discworld01OtherBooks
      discworldvandotherstories discworldvandmort DiscworldvAndMort DiscworldVAndMort
      discworldvolvsourcery discworldbookvsourcery discworldbookxmovingpictures DiscworldVolVSourcery DiscworldBookVSourcery DiscworldBookXMovingPictures DISCWORLDBOOKXMOVINGPICTURES
      discworldvoliiTheLightFantastic discworldvoliithelightfantastic discworldbookivmort DiscworldVoliiTheLightFantastic bookivmort
      Dune1WITHILLUSTRATIONSANDMORT
      RETAILBOOKVSOURCERY RETAILBOOKIILARGEPRINT 128KBPSBOOKVSOURCERY BOOKVSOURCERYRETAIL
      DISCWORLDBOOKVSOURCERY DISCWORLDBOOKIIIEQUALRITES DISCWORLDBOOKIILARGEPRINT DISCWORLDVOLUMEVSOURCERY DISCWORLDVOLIIIEQUALRITES
      DISCWORLDBKVSOURCERY DISCWORLDTOMOIILARGEPRINT DISCWORLDVOLVSOURCERY DISCWORLDVOLIVMORT DISCWORLDVOLVIWYRDSISTERS
      DiscworldBKVSOURCERY DiscworldTOMOIILARGEPRINT DiscworldVOLVSOURCERY DiscworldVOLIVMORT DiscworldVOLVIWYRDSISTERS
      DISCWORLDVOL02THELIGHTFANTASTIC DISCWORLDBK02THELIGHTFANTASTIC DISCWORLDVOL2 DISCWORLDVOL02RETAIL DISCWORLDBK02 DISCWORLDVOLUME02 DISCWORLDTOMO2 DISCWORLDBOOK02
      discworldvol02thelightfantastic discworldbk02thelightfantastic discworldvol02 discworldvolume02 discworldtomo02 Discworldvol02
      Discworld01Part244kHz Discworld01Vol288kHz Discworld01Disc244kHz Discworld01Part299kHz
      Discworld01Part2320kHz Discworld01Part2999kHz Discworld01Vol2999kHz Discworld01Disc2999kHz
      Discworld01Part299kbps Discworld01Part2123kbps
    ].each do |bad_noseries|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_noseries}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, noseries_audio_req), bad_noseries
      assert_equal false, ReleaseScorer.score(res, noseries_audio_req).breakdown[:auto_select_allowed], bad_noseries
    end
    %w[
      MP3Discworld01 RETAILFILED RETAILVOL128KBPSENGLISH DISCWORLDVOL128KBPSENGLISH DISCWORLDVOL2024 DISCWORLDBK2024
      discworldvol2024 discworldbk2024 discworldvol128kbpsenglish NODE1 SAGA2
      Booking Bookish Volition BookVault bookvault mybookvault thebookvault retailbookvault MyBookVault TheBookVault BookVibe bookvibe BOOKVIBE DiscworldVolIvory revolver involved scrapbooking provolone
      DiscworldIAndIllustrated DiscworldiAndIllustrated DiscworldOneAndRetail DiscworldIceAndFire DiscworldInAndOut
      Discworld01Android Discworld01android Discworld01ANDROID Discworld01WithIllustrations Discworld01WithIllustrationsEN Discworld01WithIllustrationsHQ
      Discworld01WITHILLUSTRATIONS Discworld01WITHILLUSTRATIONSEN Discworld01WITHILLUSTRATIONSHQ Discworld01Without
      discworldoneandretail discworldoneandillustrated discworldvandretail discworldvandillustrated discworldbookfourthedition discworldbooksixthedition discworldbooksecondedition
      AndIllustrated WithIllustrations booksixthedition bookfourthedition bookink discworld01fourthedition
      BookIllustrations bookillustrations bookishclub BookishClub DiscworldImportant DiscworldIVory DiscworldVIdeo Discworldfourthedition Discworldsixthedition Discworldtender
      EDITOR MONITOR VISITOR CAPITOL BARITONE DONEWITH ALONEWITH STONEAND CORIANDER
      REVOLVER REVOLVERS INVOLVED INVOLVING INVOLVEMENT DEVOLVING PROVOLONE NONVOLITIONAL SCRAPBOOKING DISCWORLDVIDEO DISCWORLDBOOKVIDEO
      SCRAPBOOKING2024 INVOLVED2024 PROVOLONE2024 REVOLVERRETAIL REVOLVING2024 INVOLVEMENTRETAIL
      FILED PARTICLE VOLCANO DISCWORD
    ].each do |ok_noseries|
      ok_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{ok_noseries}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(ok_res, noseries_audio_req), ok_noseries
      assert_equal true, ReleaseScorer.score(ok_res, noseries_audio_req).breakdown[:auto_select_allowed], ok_noseries
    end

    provider_only_payload = { "series" => { "name" => "Discworld" } }
    %w[
      DiscworldBook2 DiscworldVolII DiscworldVolV DiscworldVol999 Discworld02
      DiscworldVolsIX DiscworldVolsIXRetail DiscworldBooksIXIllustrated DiscworldVolumesIX
      DiscworldIvMort DiscworldIiTheLightFantastic DiscworldivMort DiscworldiiTheLightFantastic DiscworldivMORT DiscworldiiTHELIGHTFANTASTIC DiscworldvSOURCERY
      DiscworldIVmort DiscworldIIthelightfantastic DiscworldxxiJingo DiscworldxxiJINGO Discworldtwothelightfantastic Discworldfourmort
      Discworldivmort Discworldiithelightfantastic Discworldxxijingo Discworldvsourcery DiscworldVSOURCERY DiscworldXMOVINGPICTURES Discworldxmovingpictures
      DiscworldVolVIKingdomCome DiscworldVolXLargePrint DiscworldVsourcery DiscworldVolVsourcery DiscworldXmovingpictures
      DiscworldVolVIKINGDOMCOME Discworldvolvikingdomcome Discworld01TheLightFantastic DiscworldITheLightFantastic Discworld01Mort
      chapteriithejourney chapterivthejourney chapteriiithebeginning chaptervthejourney chapterxthejourney chapteriithejourneyRetail
      AndTwoBooks AndTwoNovels AndTwoStories AndTwoNovellas TwoNovellas ThreeNovellas Discworld01TwoNovellas AndOtherNovella AndExtraStory
      andtwoshortstories ANDTWOSHORTSTORIES AndTwelveNovellas Discworld01TwelveNovellas
      andtwomoreshortstories ANDTWOMORESHORTSTORIES andtwoshortstoriesincluded AndOneNovella SetOfTwelve PackOfTwelve
      AndNewStories AndTwoUnpublishedNovellas AndUnpublishedLetters And1Novella AndOneMoreNovella PlusANovella
      AdditionalStories AdditionalNovellas AnotherNovella AnotherStory
      AndTwoLostNovellas AndTwoRareNovellas AndTwoOriginalNovellas AndThreeLostStories PlusNovellas
      chapteroneintroduction chapteronethebeginning AndOtherBooks AndOtherNovellas AndMoreTales AndMoreNovels Discworld01OtherBooks
      discworldbookfourmort discworldvolfourmort discworldbookfivesourcery
      booksixwyrdsisters volsixwyrdsisters bookfourmort volfourmort bookvsourcery bookxmovingpictures
      AndOtherStories Discworld01OtherStories
      discworldvolvsourcery discworldbookvsourcery discworldbookxmovingpictures
    ].each do |bad_prov_only|
      prov_res = SearchResult.new(
        title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_prov_only}-xpost.zip",
        seeders: 25,
        provider_payload: provider_only_payload
      )
      assert_equal true, ReleaseScorer.extra_title_words?(prov_res, noseries_audio_req), "prov_only #{bad_prov_only}"
      assert_equal false, ReleaseScorer.score(prov_res, noseries_audio_req).breakdown[:auto_select_allowed], "prov_only #{bad_prov_only}"
    end
    %w[DiscworldBook1 DiscworldVolI Discworld01 Discworld01WITHILLUSTRATIONSEN].each do |ok_prov_only|
      prov_res = SearchResult.new(
        title: "Terry Pratchett - The Colour of Magic English M4B-#{ok_prov_only}-xpost.zip",
        seeders: 25,
        provider_payload: provider_only_payload
      )
      assert_equal false, ReleaseScorer.extra_title_words?(prov_res, noseries_audio_req), "prov_only #{ok_prov_only}"
      assert_equal true, ReleaseScorer.score(prov_res, noseries_audio_req).breakdown[:auto_select_allowed], "prov_only #{ok_prov_only}"
    end

    discworld6_ebook = Book.create!(title: "Wyrd Sisters", author: "Terry Pratchett", series: "Discworld", series_position: "6", book_type: :ebook)
    discworld6_ebook_req = Request.create!(book: discworld6_ebook, user: @user, status: :pending, language: "en")
    discworld6_audio = Book.create!(title: "Wyrd Sisters", author: "Terry Pratchett", series: "Discworld", series_position: "6", book_type: :audiobook)
    discworld6_audio_req = Request.create!(book: discworld6_audio, user: @user, status: :pending, language: "en")
    %w[DiscworldVIETNAMESE02 DiscworldVIE02 DiscworldVIETNAMESE01 DiscworldVietnamese02 DiscworldVolsIX DiscworldVolsIXRetail DiscworldBooksIXIllustrated DiscworldVolumesIX].each do |bad_dw6|
      eb_res = SearchResult.new(title: "Terry Pratchett - Wyrd Sisters English EPUB-#{bad_dw6}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(eb_res, discworld6_ebook_req), "dw6 ebook #{bad_dw6}"
      assert_equal false, ReleaseScorer.score(eb_res, discworld6_ebook_req).breakdown[:auto_select_allowed], "dw6 ebook #{bad_dw6}"
      au_res = SearchResult.new(title: "Terry Pratchett - Wyrd Sisters English M4B-#{bad_dw6}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(au_res, discworld6_audio_req), "dw6 audio #{bad_dw6}"
      assert_equal false, ReleaseScorer.score(au_res, discworld6_audio_req).breakdown[:auto_select_allowed], "dw6 audio #{bad_dw6}"
    end
    %w[DiscworldVIETNAMESE DiscworldBookVIEnglish DiscworldBOOKVIENGLISH DiscworldBookVIEdition DiscworldVolSix discworldvolsix discworldbooksix].each do |ok_dw6|
      dw6_ok_eb = SearchResult.new(title: "Terry Pratchett - Wyrd Sisters English EPUB-#{ok_dw6}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw6_ok_eb, discworld6_ebook_req), "dw6 ebook #{ok_dw6}"
      assert_equal true, ReleaseScorer.score(dw6_ok_eb, discworld6_ebook_req).breakdown[:auto_select_allowed], "dw6 ebook #{ok_dw6}"
      dw6_ok_au = SearchResult.new(title: "Terry Pratchett - Wyrd Sisters English M4B-#{ok_dw6}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw6_ok_au, discworld6_audio_req), "dw6 audio #{ok_dw6}"
      assert_equal true, ReleaseScorer.score(dw6_ok_au, discworld6_audio_req).breakdown[:auto_select_allowed], "dw6 audio #{ok_dw6}"
    end

    discworld2_ebook = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    discworld2_ebook_req = Request.create!(book: discworld2_ebook, user: @user, status: :pending, language: "en")
    dw2_ok = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVIETNAMESE02-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(dw2_ok, discworld2_ebook_req)
    assert_equal true, ReleaseScorer.score(dw2_ok, discworld2_ebook_req).breakdown[:auto_select_allowed]
    dw2_illus = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-DiscworldIIIllustrated-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(dw2_illus, discworld2_ebook_req)
    assert_equal true, ReleaseScorer.score(dw2_illus, discworld2_ebook_req).breakdown[:auto_select_allowed]
    discworld4_ebook = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    discworld4_ebook_req = Request.create!(book: discworld4_ebook, user: @user, status: :pending, language: "en")
    %w[DiscworldivRetail DiscworldIvRetail DiscworldIVRetail DiscworldivRETAIL DiscworldIVretail].each do |ok_dw4|
      dw4_ok = SearchResult.new(title: "Terry Pratchett - Mort English EPUB-#{ok_dw4}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw4_ok, discworld4_ebook_req), ok_dw4
      assert_equal true, ReleaseScorer.score(dw4_ok, discworld4_ebook_req).breakdown[:auto_select_allowed], ok_dw4
    end
    discworld20_ebook = Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :ebook)
    discworld20_ebook_req = Request.create!(book: discworld20_ebook, user: @user, status: :pending, language: "en")
    discworld21_ebook = Book.create!(title: "Jingo", author: "Terry Pratchett", series: "Discworld", series_position: "21", book_type: :ebook)
    discworld21_ebook_req = Request.create!(book: discworld21_ebook, user: @user, status: :pending, language: "en")
    %w[DiscworldXXIjingo DiscworldXXIJINGO DiscworldXXIJingo Discworldxxijingo DiscworldxxiJingo DiscworldxxiJINGO DiscworldxxijingoRetail DiscworldXXIJINGORetail DiscworldXXIIllustrated].each do |bad_dw20|
      dw20_bad = SearchResult.new(title: "Terry Pratchett - Hogfather English EPUB-#{bad_dw20}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(dw20_bad, discworld20_ebook_req), "dw20 #{bad_dw20}"
      assert_equal false, ReleaseScorer.score(dw20_bad, discworld20_ebook_req).breakdown[:auto_select_allowed], "dw20 #{bad_dw20}"
    end
    %w[DiscworldXXIllustrated DiscworldXXIllustrations].each do |ok_dw20|
      dw20_ok = SearchResult.new(title: "Terry Pratchett - Hogfather English EPUB-#{ok_dw20}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw20_ok, discworld20_ebook_req), "dw20 #{ok_dw20}"
      assert_equal true, ReleaseScorer.score(dw20_ok, discworld20_ebook_req).breakdown[:auto_select_allowed], "dw20 #{ok_dw20}"
    end
    %w[DiscworldXXjingo DiscworldXXJINGO DiscworldXXJingo DiscworldXXIllustrated DiscworldXXIllustrations].each do |bad_dw21|
      dw21_bad = SearchResult.new(title: "Terry Pratchett - Jingo English EPUB-#{bad_dw21}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(dw21_bad, discworld21_ebook_req), "dw21 #{bad_dw21}"
      assert_equal false, ReleaseScorer.score(dw21_bad, discworld21_ebook_req).breakdown[:auto_select_allowed], "dw21 #{bad_dw21}"
    end
    %w[DiscworldxxiRetail DiscworldxxiRETAIL DiscworldXXIIllustrated DiscworldXXIIllustrations].each do |ok_dw21|
      dw21_ok = SearchResult.new(title: "Terry Pratchett - Jingo English EPUB-#{ok_dw21}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw21_ok, discworld21_ebook_req), ok_dw21
      assert_equal true, ReleaseScorer.score(dw21_ok, discworld21_ebook_req).breakdown[:auto_select_allowed], ok_dw21
    end
    %w[DiscworldIIllustrated DiscworldIIllustrations DiscworldIILLUSTRATIONS Discworldiillustrated Discworldiillustrations].each do |ok_dw1_illus|
      dw1_ok = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_dw1_illus}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw1_ok, discworld_ebook_req), "dw1 #{ok_dw1_illus}"
      assert_equal true, ReleaseScorer.score(dw1_ok, discworld_ebook_req).breakdown[:auto_select_allowed], "dw1 #{ok_dw1_illus}"
      dw1_unwrapped = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_dw1_illus}", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw1_unwrapped, discworld_ebook_req), "dw1 unwrapped #{ok_dw1_illus}"
      dw2_bad = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw1_illus}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(dw2_bad, discworld2_ebook_req), "dw2 #{ok_dw1_illus}"
      assert_equal false, ReleaseScorer.score(dw2_bad, discworld2_ebook_req).breakdown[:auto_select_allowed], "dw2 #{ok_dw1_illus}"
    end
    %w[DiscworldIIIllustrations Discworldiiillustrated Discworldiiillustrations].each do |ok_dw2_illus|
      dw2_ok = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2_illus}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw2_ok, discworld2_ebook_req), "dw2 #{ok_dw2_illus}"
      assert_equal true, ReleaseScorer.score(dw2_ok, discworld2_ebook_req).breakdown[:auto_select_allowed], "dw2 #{ok_dw2_illus}"
      dw1_bad = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_dw2_illus}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(dw1_bad, discworld_ebook_req), "dw1 #{ok_dw2_illus}"
      assert_equal false, ReleaseScorer.score(dw1_bad, discworld_ebook_req).breakdown[:auto_select_allowed], "dw1 #{ok_dw2_illus}"
    end
    discworld17_ebook = Book.create!(title: "Interesting Times", author: "Terry Pratchett", series: "Discworld", series_position: "17", book_type: :ebook)
    discworld17_ebook_req = Request.create!(book: discworld17_ebook, user: @user, status: :pending, language: "en")
    discworld18_ebook = Book.create!(title: "Maskerade", author: "Terry Pratchett", series: "Discworld", series_position: "18", book_type: :ebook)
    discworld18_ebook_req = Request.create!(book: discworld18_ebook, user: @user, status: :pending, language: "en")
    %w[DiscworldXVIIInterestingTimes Discworldxviiinterestingtimes DiscworldXVIIINTERESTINGTIMES].each do |dw17_grp|
      dw17_res = SearchResult.new(title: "Terry Pratchett - Interesting Times English EPUB-#{dw17_grp}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw17_res, discworld17_ebook_req), "dw17 #{dw17_grp}"
      assert_equal true, ReleaseScorer.score(dw17_res, discworld17_ebook_req).breakdown[:auto_select_allowed], "dw17 #{dw17_grp}"
      dw18_res = SearchResult.new(title: "Terry Pratchett - Maskerade English EPUB-#{dw17_grp}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(dw18_res, discworld18_ebook_req), "dw18 #{dw17_grp}"
      assert_equal false, ReleaseScorer.score(dw18_res, discworld18_ebook_req).breakdown[:auto_select_allowed], "dw18 #{dw17_grp}"
    end
    %w[Discworldvintageretail Discworldvikingpress DiscworldVintageRetail DiscworldVikingPress Discworldxmasedition DiscworldXMASEDITION Discworldxrayenabled DiscworldXmasEdition DiscworldXrayEnabled].each do |ok_pub_grp|
      dw1_pub = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_pub_grp}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw1_pub, discworld_ebook_req), ok_pub_grp
      assert_equal true, ReleaseScorer.score(dw1_pub, discworld_ebook_req).breakdown[:auto_select_allowed], ok_pub_grp
    end
    %w[
      DiscworldITHECOLOUROFMAGIC Discworldithecolourofmagic DiscworldITheColourOfMagic
      DiscworldIthecolourofmagic DiscworldVolIthecolourofmagic DiscworldItheColourOfMagic
      Discworlditunes04Mort DiscworldinternetarchiveIVMort DiscworldITUNES04MORT
      DiscworldINENGLISH04MORT Discworlditunes01ColourOfMagic
    ].each do |bad_dw2_single|
      dw2_s = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2_single}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(dw2_s, discworld2_ebook_req), "dw2 #{bad_dw2_single}"
      assert_equal false, ReleaseScorer.score(dw2_s, discworld2_ebook_req).breakdown[:auto_select_allowed], "dw2 #{bad_dw2_single}"
    end
    %w[
      DiscworldINENGLISH Discworldinternetarchive Discworldibooks Discworlditunes
      Discworldinenglish DiscworldInEnglish DiscworldInternetArchive
      DiscworldiBooks DiscworldiTunes Discworld02iBooks Discworld02InternetArchive Discworld02VikingPress
    ].each do |ok_dw2_source|
      dw2_src = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2_source}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw2_src, discworld2_ebook_req), "dw2 #{ok_dw2_source}"
      assert_equal true, ReleaseScorer.score(dw2_src, discworld2_ebook_req).breakdown[:auto_select_allowed], "dw2 #{ok_dw2_source}"
    end
    discworld9_accented = Book.create!(title: "Éric", author: "Terry Pratchett", series: "Discworld", series_position: "9", book_type: :ebook)
    discworld9_accented_req = Request.create!(book: discworld9_accented, user: @user, status: :pending, language: "en")
    %w[Discworldixeric DiscworldIXERIC DiscworldIXEric].each do |ok_eric|
      eric_res = SearchResult.new(title: "Terry Pratchett - Éric English EPUB-#{ok_eric}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(eric_res, discworld9_accented_req), ok_eric
      assert_equal true, ReleaseScorer.score(eric_res, discworld9_accented_req).breakdown[:auto_select_allowed], ok_eric
    end
    %w[
      chapteriithejourney chapterivthejourney chapteriiithebeginning chaptervthejourney chapterxthejourney
      AndTwoBooks AndTwoNovels AndTwoStories AndTwoNovellas TwoNovellas ThreeNovellas Discworld01TwoNovellas
      AndOtherNovella AndExtraStory andtwoshortstories ANDTWOSHORTSTORIES AndTwelveNovellas Discworld01TwelveNovellas
      andtwomoreshortstories ANDTWOMORESHORTSTORIES andtwoshortstoriesincluded AndOneNovella SetOfTwelve PackOfTwelve
      AndNewStories AndTwoUnpublishedNovellas AndUnpublishedLetters And1Novella AndOneMoreNovella PlusANovella
      AdditionalStories AdditionalNovellas AnotherNovella AnotherStory
      AndTwoLostNovellas AndTwoRareNovellas AndTwoOriginalNovellas AndThreeLostStories PlusNovellas
    ].each do |bad_nometa|
      nometa_bad = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_nometa}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(nometa_bad, noseries_audio_req), "nometa #{bad_nometa}"
      assert_equal false, ReleaseScorer.score(nometa_bad, noseries_audio_req).breakdown[:auto_select_allowed], "nometa #{bad_nometa}"
    end
    %w[
      BookIllustrations bookillustrations bookishclub BookishClub
      MotherBookshop MotherBookshelf motherbookshop motherbookshelf MOTHERBOOKSHOP MOTHERBOOKSHELF
      OtherBookshop MoreBookstore BrotherBooks Acme2024Books
    ].each do |ok_unwrapped|
      unwrapped_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{ok_unwrapped}", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(unwrapped_res, noseries_audio_req), ok_unwrapped
      assert_equal true, ReleaseScorer.score(unwrapped_res, noseries_audio_req).breakdown[:auto_select_allowed], ok_unwrapped
      wrapped_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{ok_unwrapped}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(wrapped_res, noseries_audio_req), "wrapped #{ok_unwrapped}"
      assert_equal true, ReleaseScorer.score(wrapped_res, noseries_audio_req).breakdown[:auto_select_allowed], "wrapped #{ok_unwrapped}"
    end
    noseries_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    noseries_ebook_req = Request.create!(book: noseries_ebook, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Two Novellas) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby, Other Novellas) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Josh Kirby and Other Novellas English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Josh Kirby and Two Novellas English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Two Novels) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Other Stories) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Two Fables) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby, Two Fables) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Josh Kirby and Two Fables English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Other Writings) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Unpublished Letters) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Josh Kirby and Unpublished Letters English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Unpublished Sketches) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Equal Rites) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Josh Kirby and Equal Rites English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Terry Pratchett and Small Gods) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Terry Pratchett and Small Gods English EPUB"
    ].each do |bad_illus_coll|
      res = SearchResult.new(title: bad_illus_coll, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, noseries_ebook_req), bad_illus_coll
      assert_equal false, ReleaseScorer.score(res, noseries_ebook_req).breakdown[:auto_select_allowed], bad_illus_coll
    end
    [
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Two More Novellas Included) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Two Novellas) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Other Writings) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Unpublished Novellas) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and New Stories) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and One Novella) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and New Poetry) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and New Fiction) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Equal Rites) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and A Memoir) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and A Diary) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and A Journal) English M4B"
    ].each do |bad_narr_coll|
      res = SearchResult.new(title: bad_narr_coll, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, noseries_audio_req), bad_narr_coll
      assert_equal false, ReleaseScorer.score(res, noseries_audio_req).breakdown[:auto_select_allowed], bad_narr_coll
    end
    grrm_narr_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "George R. R. Martin", book_type: :audiobook)
    grrm_narr_req = Request.create!(book: grrm_narr_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Equal Rites) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Small Gods) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Unfinished Novella) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Unfinished Manuscript) English M4B"
    ].each do |bad_grrm_narr|
      res = SearchResult.new(title: bad_grrm_narr, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, grrm_narr_req), bad_grrm_narr
      assert_equal false, ReleaseScorer.score(res, grrm_narr_req).breakdown[:auto_select_allowed], bad_grrm_narr
    end
    corroborated_narr_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer", book_type: :audiobook)
    corroborated_narr_req = Request.create!(book: corroborated_narr_book, user: @user, status: :pending, language: "en")
    two_narr_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    two_narr_req = Request.create!(book: two_narr_book, user: @user, status: :pending, language: "en")
    [
      [ corroborated_narr_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Stephen Briggs) English M4B", nil ],
      [ two_narr_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Stephen Briggs) English M4B", nil ],
      [ noseries_audio_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Stephen Briggs) English M4B", { "narrators" => [ "Nigel Planer", "Stephen Briggs" ] } ],
      [ noseries_audio_req, "Terry Pratchett - The Colour of Magic (Read by Novella Nelson) English M4B", nil ],
      [ noseries_audio_req, "Terry Pratchett - The Colour of Magic (Read by Steven Novella) English M4B", nil ]
    ].each do |req_item, ok_narr, payload|
      res = SearchResult.new(title: ok_narr, seeders: 25, provider_payload: payload)
      assert_equal false, ReleaseScorer.extra_title_words?(res, req_item), ok_narr
      assert_equal true, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], ok_narr
    end
    [
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Thomas More) English EPUB"
    ].each do |ok_illus|
      res = SearchResult.new(title: ok_illus, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, noseries_ebook_req), ok_illus
      assert_equal true, ReleaseScorer.score(res, noseries_ebook_req).breakdown[:auto_select_allowed], ok_illus
    end
    discworld9_ebook = Book.create!(title: "Eric", author: "Terry Pratchett", series: "Discworld", series_position: "9", book_type: :ebook)
    discworld9_ebook_req = Request.create!(book: discworld9_ebook, user: @user, status: :pending, language: "en")
    %w[DiscworldVolsIX DiscworldVolsIXRetail DiscworldBooksIXIllustrated DiscworldVolumesIX].each do |ok_dw9|
      dw9_ok = SearchResult.new(title: "Terry Pratchett - Eric English EPUB-#{ok_dw9}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(dw9_ok, discworld9_ebook_req), ok_dw9
      assert_equal true, ReleaseScorer.score(dw9_ok, discworld9_ebook_req).breakdown[:auto_select_allowed], ok_dw9
    end
    %w[DiscworldVolSix discworldvolsix discworldbooksix].each do |bad_dw9|
      dw9_bad = SearchResult.new(title: "Terry Pratchett - Eric English EPUB-#{bad_dw9}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(dw9_bad, discworld9_ebook_req), bad_dw9
      assert_equal false, ReleaseScorer.score(dw9_bad, discworld9_ebook_req).breakdown[:auto_select_allowed], bad_dw9
    end
    assert_empty ReleaseScorer::COMPACT_ORDINAL_EDITION_HEADS - ReleaseScorer::COMPACT_BENIGN_SERIES_AFFIXES

    discworld_ebook_fr = Request.create!(book: discworld_ebook, user: @user, status: :pending, language: "fr")
    %w[DiscworldFREPUB02 DiscworldESPDF02 FREPUBDiscworld02 ESPDFDiscworld02].each do |bad_ebook_group|
      ebook_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic French EPUB-#{bad_ebook_group}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_res, discworld_ebook_fr), bad_ebook_group
      assert_equal false, ReleaseScorer.score(ebook_res, discworld_ebook_fr).breakdown[:auto_select_allowed], bad_ebook_group
    end
    %w[DiscworldFREPUB01 DiscworldESPDF01 FREPUBDiscworld01 ESPDFDiscworld01 DiscworldFREPUB].each do |ok_ebook_group|
      ebook_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic French EPUB-#{ok_ebook_group}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(ebook_res, discworld_ebook_fr), ok_ebook_group
      assert_equal true, ReleaseScorer.score(ebook_res, discworld_ebook_fr).breakdown[:auto_select_allowed], ok_ebook_group
    end

    wyrd = Book.create!(title: "Wyrd Sisters", author: "Terry Pratchett", series: "Discworld", series_position: "6", book_type: :audiobook)
    wyrd_req = Request.create!(book: wyrd, user: @user, status: :pending, language: "en")
    %w[DiscworldSIXTHEDITION02 DiscworldSixthEdition02 DiscworldSIXTHEDITION01 DiscworldSIXTHEN02 DiscworldSIXTHEN01 DiscworldBOOKTWONEWEDITION DiscworldTWONEWEDITION DiscworldTWOBOOKS DiscworldTwoTheLightFantastic DiscworldBOOKIINEWEDITION DiscworldVFIINEWEDITION DiscworldBOOKIIIEQUALRITES DiscworldBOOKIILARGEPRINT DiscworldIILLUSTRATED DiscworldIIILLUSTRATED DiscworldIVMORT].each do |bad_wyrd|
      res = SearchResult.new(title: "Terry Pratchett - Wyrd Sisters English M4B-#{bad_wyrd}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, wyrd_req), bad_wyrd
      assert_equal false, ReleaseScorer.score(res, wyrd_req).breakdown[:auto_select_allowed], bad_wyrd
    end
    %w[DiscworldSIXTHEDITION06 DiscworldSixthEdition06 DiscworldSIX DiscworldSIXRETAIL DiscworldVFI].each do |ok_wyrd|
      res = SearchResult.new(title: "Terry Pratchett - Wyrd Sisters English M4B-#{ok_wyrd}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, wyrd_req), ok_wyrd
      assert_equal true, ReleaseScorer.score(res, wyrd_req).breakdown[:auto_select_allowed], ok_wyrd
    end

    discworld2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    discworld2_req = Request.create!(book: discworld2, user: @user, status: :pending, language: "en")
    %w[DiscworldIILLUSTRATED DiscworldIITALIAN DiscworldBOOKIILLUSTRATED].each do |bad_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, discworld2_req), bad_dw2
      assert_equal false, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], bad_dw2
    end
    %w[DiscworldIIILLUSTRATED DiscworldBOOKIIILLUSTRATED DiscworldSIXTHEN02].each do |ok_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld2_req), ok_dw2
      assert_equal true, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], ok_dw2
    end
  end

  test "allows revised and expanded edition notes with conjunctions while keeping annotated notes manual" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    plain_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    plain_ebook_req = Request.create!(book: plain_ebook, user: @user, status: :pending, language: "en")
    plain_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    plain_audio_req = Request.create!(book: plain_audio, user: @user, status: :pending, language: "en")

    [
      "(Revised and Expanded Edition)",
      "(Revised & Expanded Edition)",
      "(Revised and Expanded)",
      "(Revised & Expanded)",
      "[Revised and Expanded]",
      "(Revised, Updated, and Expanded Edition)",
      "(Updated & Expanded)",
      "(First Edition)",
      "(Second Revised Edition)",
      "(Fourteenth Edition)",
      "(Fiftieth Anniversary Edition)",
      "(2nd Revised, Updated, and Expanded Edition)"
    ].each do |edition_note|
      ebook_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English #{edition_note} EPUB", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(ebook_res, plain_ebook_req), "ebook #{edition_note}"
      assert_equal true, ReleaseScorer.score(ebook_res, plain_ebook_req).breakdown[:auto_select_allowed], "ebook #{edition_note}"

      audio_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English #{edition_note} M4B", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(audio_res, plain_audio_req), "audio #{edition_note}"
      assert_equal true, ReleaseScorer.score(audio_res, plain_audio_req).breakdown[:auto_select_allowed], "audio #{edition_note}"
    end

    hobbit = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    hobbit_req = Request.create!(book: hobbit, user: @user, status: :pending, language: "en")
    [
      "J R R Tolkien - The Hobbit (Revised and Expanded Edition) (retail) (epub)",
      "J R R Tolkien - The Hobbit (First Edition) (retail) (epub)"
    ].each do |hobbit_title|
      hobbit_res = SearchResult.new(title: hobbit_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(hobbit_res, hobbit_req), hobbit_title
      assert_equal true, ReleaseScorer.score(hobbit_res, hobbit_req).breakdown[:auto_select_allowed], hobbit_title
    end

    [ "(Annotated Edition)", "(Revised and Annotated Edition)", "(First Annotated Edition)", "(First Book)", "(Study Guide)" ].each do |deriv_note|
      ebook_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English #{deriv_note} EPUB", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(ebook_res, plain_ebook_req), deriv_note
      assert_equal false, ReleaseScorer.score(ebook_res, plain_ebook_req).breakdown[:auto_select_allowed], deriv_note
    end
  end

  test "inline illustrator credit continuation check copies bounded bytes linearly across repeated credits" do
    hobbit = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    hobbit_req = Request.create!(book: hobbit, user: @user, status: :pending, language: "en")
    target_methods = %i[
      strip_inline_illustrator_credit_in_tag
      overcap_author_continuation_at?
      overcap_author_continuation?
      author_continuation_at?
      author_continuation?
      continuation_prefix_at
      continuation_prefix
    ]

    counts = [ 80, 160, 320 ]
    stats_by_n = counts.to_h do |n|
      tag = "(#{'Illustrated by Alan Lee, 1st Edition, ' * n}retail)"
      res = SearchResult.new(title: "J. R. R. Tolkien - The Hobbit #{tag} English EPUB", seeders: 25)
      scorer = ReleaseScorer.new(res, hobbit_req)
      depth = 0
      slice_count = 0
      slice_bytes = 0
      tp_call = TracePoint.new(:call) do |tp|
        depth += 1 if tp.defined_class == ReleaseScorer && target_methods.include?(tp.method_id)
      end
      tp_ret = TracePoint.new(:return) do |tp|
        depth -= 1 if tp.defined_class == ReleaseScorer && target_methods.include?(tp.method_id)
      end
      tp_slice = TracePoint.new(:c_return) do |tp|
        if depth.positive? && tp.defined_class == String && tp.method_id == :byteslice
          val = tp.return_value
          if val.is_a?(String)
            slice_count += 1
            slice_bytes += val.bytesize
          end
        end
      end
      begin
        tp_call.enable
        tp_ret.enable
        tp_slice.enable
        assert_equal false, scorer.send(:extra_title_words?)
      ensure
        tp_slice.disable
        tp_ret.disable
        tp_call.disable
      end
      assert_operator slice_count, :>=, n
      assert_operator slice_bytes, :>, 0
      [ n, slice_bytes ]
    end

    assert_operator stats_by_n[320], :<=, stats_by_n[80] * 5
    assert_operator stats_by_n[320], :<=, 320 * 32
  end

  test "enforces publisher tail digits, wrapped multi-narrator corroboration, source-prefixed conflicts, compact singular/qualified additions, symmetric multi-illustrator corroboration, and exact title ocr substrings" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    discworld2_ebook = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    discworld2_req = Request.create!(book: discworld2_ebook, user: @user, status: :pending, language: "en")
    %w[
      Discworld02VikingBook04
      Discworld02VintageBook3
      Discworld02VikingBooks04
      Discworldipad04Mort
      DiscworldIPAD04MORT
      Discworldicloud04Mort
      Discworldimprint04Mort
      DiscworldVikingPress04Mort
    ].each do |bad_tag|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_tag}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, discworld2_req), bad_tag
      assert_equal false, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], bad_tag
    end
    viking_press_ok = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-Discworld02VikingPress-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(viking_press_ok, discworld2_req)
    assert_equal true, ReleaseScorer.score(viking_press_ok, discworld2_req).breakdown[:auto_select_allowed]

    two_narr_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    two_narr_req = Request.create!(book: two_narr_book, user: @user, status: :pending, language: "en")
    plain_audio_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    plain_audio_req = Request.create!(book: plain_audio_book, user: @user, status: :pending, language: "en")
    grrm_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "George R. R. Martin", book_type: :audiobook)
    grrm_req = Request.create!(book: grrm_book, user: @user, status: :pending, language: "en")
    narrator_payload = { "narrators" => [ "Nigel Planer", "Stephen Briggs" ] }
    [
      [ two_narr_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Small Gods) English M4B-NODE-xpost.zip", nil ],
      [ two_narr_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Equal Rites) English M4B-NODE-xpost.zip", nil ],
      [ two_narr_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Small Gods) English M4B", nil ],
      [ plain_audio_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Small Gods) English M4B-NODE-xpost.zip", narrator_payload ],
      [ plain_audio_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Equal Rites) English M4B-NODE-xpost.zip", narrator_payload ],
      [ grrm_req, "Terry Pratchett - The Colour of Magic (Read by George R.R. Martin and Small Gods) English M4B-NODE-xpost.zip", nil ],
      [ grrm_req, "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Mort) English M4B-NODE-xpost.zip", nil ]
    ].each do |req_item, bad_title, payload|
      res = SearchResult.new(title: bad_title, seeders: 25, provider_payload: payload)
      assert_equal true, ReleaseScorer.extra_title_words?(res, req_item), bad_title
      assert_equal false, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], bad_title
    end
    [
      [ two_narr_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Stephen Briggs) English M4B-NODE-xpost.zip", nil ],
      [ plain_audio_req, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Stephen Briggs) English M4B-NODE-xpost.zip", narrator_payload ]
    ].each do |req_item, ok_title, payload|
      res = SearchResult.new(title: ok_title, seeders: 25, provider_payload: payload)
      assert_equal false, ReleaseScorer.extra_title_words?(res, req_item), ok_title
      assert_equal true, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], ok_title
    end

    %w[
      PlusNovellaIncluded
      PlusStory
      PlusNovel
      AndTwoUnseenStoriesIncluded
      PlusTwoUnreleasedNovellas
      NewStoriesIncluded
      NewNovellasIncluded
      NewTalesIncluded
      NewNovellaIncluded
      NewStoryIncluded
    ].each do |bad_add|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_add}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_audio_req), bad_add
      assert_equal false, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], bad_add
    end

    plain_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    plain_ebook_req = Request.create!(book: plain_ebook, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods and Terry Pratchett) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods and Terry Pratchett English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Wyrd Sisters and Terry Pratchett) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Terry Pratchett and Small Gods) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Terry Pratchett) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Terry Pratchett and Josh Kirby) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods, Terry Pratchett, 75th Anniversary Edition) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods, Terry Pratchett English EPUB"
    ].each do |bad_illus|
      res = SearchResult.new(title: bad_illus, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_ebook_req), bad_illus
      assert_equal false, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], bad_illus
    end

    good_omens = Book.create!(title: "Good Omens", author: "Terry Pratchett and Neil Gaiman", book_type: :ebook)
    good_omens_req = Request.create!(book: good_omens, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett and Neil Gaiman - Good Omens (Illustrated by Terry Pratchett and Neil Gaiman) English EPUB",
      "Terry Pratchett and Neil Gaiman - Good Omens Illustrated by Terry Pratchett and Neil Gaiman English EPUB",
      "Terry Pratchett and Neil Gaiman - Good Omens (Illustrated by Terry Pratchett, Neil Gaiman, 75th Anniversary Edition) English EPUB"
    ].each do |ok_dual_author|
      res = SearchResult.new(title: ok_dual_author, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, good_omens_req), ok_dual_author
      assert_equal true, ReleaseScorer.score(res, good_omens_req).breakdown[:auto_select_allowed], ok_dual_author
    end

    democracy = Book.create!(title: "Democracy in America", author: "Alexis de Tocqueville", series: "Classics", series_position: "1", book_type: :ebook)
    democracy_req = Request.create!(book: democracy, user: @user, status: :pending, language: "en")
    democracy_res = SearchResult.new(title: "Alexis de Tocqueville - Democracy in America English EPUB-Classics01DemocracyInAmerica-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(democracy_res, democracy_req)
    assert_equal true, ReleaseScorer.score(democracy_res, democracy_req).breakdown[:auto_select_allowed]

    socratic = Book.create!(title: "The Socratic Method", author: "Ward Farnsworth", series: "Classics", series_position: "1", book_type: :ebook)
    socratic_req = Request.create!(book: socratic, user: @user, status: :pending, language: "en")
    socratic_res = SearchResult.new(title: "Ward Farnsworth - The Socratic Method English EPUB-Classics01TheSocraticMethod-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(socratic_res, socratic_req)
    assert_equal true, ReleaseScorer.score(socratic_res, socratic_req).breakdown[:auto_select_allowed]
  end

  test "closes publisher boundary suffixes, post-group narrator legacy bypass, punctuated narrator conjunctions, illustrator comma-and/semicolon continuations, connected qualified extra works, uncorroborated compact series groups, and quadratic narrator lookups" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    discworld2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    discworld2_req = Request.create!(book: discworld2, user: @user, status: :pending, language: "en")
    %w[
      DiscworldVikingPublishers04Mort
      DiscworldVikingPublisher04Mort
      DiscworldVikingEditions04Mort
      DiscworldVikingReleases04Mort
      DiscworldViking04Mort
      DiscworldVintage04Mort
      DiscworldVikingPress04Mort
      DiscworldGollancz04Mort
    ].each do |bad_pub|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_pub}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, discworld2_req), bad_pub
      assert_equal false, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], bad_pub
    end
    ok_pub = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-Discworld02VikingPress-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_pub, discworld2_req)
    assert_equal true, ReleaseScorer.score(ok_pub, discworld2_req).breakdown[:auto_select_allowed]

    np1_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer", book_type: :audiobook)
    np1_req = Request.create!(book: np1_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic English M4B-NODE (Read by Nigel Planer and Small Gods)",
      "Terry Pratchett - The Colour of Magic English M4B-NODE.zip (Read by Nigel Planer and Small Gods)",
      "Terry Pratchett - The Colour of Magic English M4B-xpost [Narrated by Nigel Planer and Equal Rites]"
    ].each do |bad_post_group|
      res = SearchResult.new(title: bad_post_group, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np1_req), bad_post_group
      assert_equal false, ReleaseScorer.score(res, np1_req).breakdown[:auto_select_allowed], bad_post_group
    end

    np2_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    np2_req = Request.create!(book: np2_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Read by Nigel.Planer.and.Small.Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.and.Small.Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.and.Equal Rites) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer-and-Small Gods) English M4B-NODE-xpost.zip"
    ].each do |bad_punct_narr|
      res = SearchResult.new(title: bad_punct_narr, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np2_req), bad_punct_narr
      assert_equal false, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], bad_punct_narr
    end
    ok_punct_narr = SearchResult.new(title: "Terry Pratchett - The Colour of Magic (Read by Nigel.Planer.and.Stephen.Briggs) English M4B-NODE-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_punct_narr, np2_req)
    assert_equal true, ReleaseScorer.score(ok_punct_narr, np2_req).breakdown[:auto_select_allowed]

    plain_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    plain_ebook_req = Request.create!(book: plain_ebook, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods, and Terry Pratchett) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods, and Terry Pratchett English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods; Terry Pratchett) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods; Terry Pratchett English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods - Terry Pratchett) English EPUB"
    ].each do |bad_illus_sep|
      res = SearchResult.new(title: bad_illus_sep, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_ebook_req), bad_illus_sep
      assert_equal false, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], bad_illus_sep
    end
    [
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby; Collector's Edition) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby, 75th Anniversary Edition) English EPUB"
    ].each do |ok_illus_sep|
      res = SearchResult.new(title: ok_illus_sep, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, plain_ebook_req), ok_illus_sep
      assert_equal true, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], ok_illus_sep
    end

    plain_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    plain_audio_req = Request.create!(book: plain_audio, user: @user, status: :pending, language: "en")
    %w[
      PlusASecondNovel
      PlusUnreleasedNovella
      PlusUnseenStoriesIncluded
      WithAnUnseenStory
      AndAnUnseenNovella
      plusasecondnovel
      plusunreleasednovella
      plusunseenstoriesincluded
      withanunseenstory
      andanunseennovella
    ].each do |bad_conn_qual|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_conn_qual}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_audio_req), bad_conn_qual
      assert_equal false, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], bad_conn_qual
    end
    %w[AndersenBooks AndersonBooks WitherspoonBooks MotherBookshop BookishClub].each do |ok_group|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{ok_group}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, plain_audio_req), ok_group
      assert_equal true, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], ok_group
    end

    pos1_noseries_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series_position: "1", book_type: :ebook)
    pos1_noseries_req = Request.create!(book: pos1_noseries_book, user: @user, status: :pending, language: "en")
    [ plain_ebook_req, pos1_noseries_req ].each do |req_item|
      %w[Discworld04Mort Discworld4Mort Discworld14Mort].each do |bad_uncorr_series|
        res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{bad_uncorr_series}-xpost.zip", seeders: 25)
        assert_equal true, ReleaseScorer.extra_title_words?(res, req_item), bad_uncorr_series
        assert_equal false, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], bad_uncorr_series
      end
    end
    %w[NODE1 SAGA2 NODE01Retail SAGA02EPUB NODE1stEdition].each do |ok_numbered_group|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_numbered_group}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, plain_ebook_req), ok_numbered_group
      assert_equal true, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], ok_numbered_group
    end

    counts = [ 16, 32, 64 ]
    [ "", "-NODE-xpost.zip" ].each do |suffix|
      passes_by_count = counts.to_h do |count|
        repeated = "(Read by Nigel Planer and Jim Dale) " * count
        repeated_title = "Terry Pratchett - The Colour of Magic #{repeated}English M4B#{suffix}"
        legacy_passes = 0
        tp_legacy = TracePoint.new(:call) do |tp|
          legacy_passes += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :strip_legacy_metadata_tags
        end
        tp_legacy.enable { ReleaseScorer.score(SearchResult.new(title: repeated_title, seeders: 25), np1_req) }
        [ count, legacy_passes ]
      end
      assert_equal passes_by_count[16], passes_by_count[32], "suffix=#{suffix} #{passes_by_count.inspect}"
      assert_equal passes_by_count[16], passes_by_count[64], "suffix=#{suffix} #{passes_by_count.inspect}"
      assert_operator passes_by_count[64], :<=, 12, "suffix=#{suffix} #{passes_by_count.inspect}"
    end

    counts.each do |count|
      repeated = "(Read by Nigel Planer and Jim Dale) " * count
      narrators = (1..count).map { |i| "Narrator#{i} Surname#{i}" }
      phrase_calls = 0
      tp_phrase = TracePoint.new(:call) do |tp|
        phrase_calls += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :phrase_lists_for
      end
      res = SearchResult.new(
        title: "Terry Pratchett - The Colour of Magic #{repeated}English M4B",
        seeders: 25,
        provider_payload: { "narrators" => narrators }
      )
      tp_phrase.enable { ReleaseScorer.score(res, plain_audio_req) }
      assert_operator phrase_calls, :<=, count + 10, "count=#{count} phrase_calls=#{phrase_calls}"
    end
  end

  test "preserves base legacy metadata preparation and trailing one-file scene groups while blocking punctuated two-letter conjunctions, unbracketed dash continuations, lowercase a-article works, bare publisher alpha positions, imprint numeric conflicts, bit-prefix titles, sparse padded/roman series, and quadratic series scans" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    np1_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer", book_type: :audiobook)
    np1_req = Request.create!(book: np1_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Jim Dale) English M4B-NODE (2024)",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Jim Dale) English M4B-NODE [2024]",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Jim Dale) English M4B-NODE 128 kbps"
    ].each do |ok_legacy_meta|
      res = SearchResult.new(title: ok_legacy_meta, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, np1_req), ok_legacy_meta
      assert_equal true, ReleaseScorer.score(res, np1_req).breakdown[:auto_select_allowed], ok_legacy_meta
    end
    [
      "Terry Pratchett - The Colour of Magic English M4B-NODE (Read by Nigel Planer and Small Gods) (2024)",
      "Terry Pratchett - The Colour of Magic English M4B-NODE (Read by Nigel Planer and Small Gods) 128 kbps"
    ].each do |bad_post_meta|
      res = SearchResult.new(title: bad_post_meta, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np1_req), bad_post_meta
      assert_equal false, ReleaseScorer.score(res, np1_req).breakdown[:auto_select_allowed], bad_post_meta
    end

    plain_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    plain_audio_req = Request.create!(book: plain_audio, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic English M4B-NODE 1 file",
      "Terry Pratchett - The Colour of Magic English M4B-NODE 1file",
      "Terry Pratchett - The Colour of Magic English M4B-NODE 1-file"
    ].each do |ok_one_file|
      res = SearchResult.new(title: ok_one_file, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, plain_audio_req), ok_one_file
      assert_equal true, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], ok_one_file
    end

    np2_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    np2_req = Request.create!(book: np2_book, user: @user, status: :pending, language: "en")
    %w[.et. .en. .og. -et- -en- -og-].each do |sep|
      bad_title = "Terry Pratchett - The Colour of Magic (Read by Nigel Planer#{sep}Small Gods) English M4B-NODE-xpost.zip"
      res = SearchResult.new(title: bad_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np2_req), bad_title
      assert_equal false, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], bad_title
    end

    plain_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    plain_ebook_req = Request.create!(book: plain_ebook, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods - Terry Pratchett English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods \u2013 Terry Pratchett English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods \u2014 Terry Pratchett English EPUB"
    ].each do |bad_dash|
      res = SearchResult.new(title: bad_dash, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_ebook_req), bad_dash
      assert_equal false, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], bad_dash
    end
    ok_dash_ed = SearchResult.new(title: "Terry Pratchett - The Colour of Magic Illustrated by Josh Kirby - 75th Anniversary Edition English EPUB", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_dash_ed, plain_ebook_req)
    assert_equal true, ReleaseScorer.score(ok_dash_ed, plain_ebook_req).breakdown[:auto_select_allowed]

    %w[andafinalstory andasixthnovel withasixthnovel withaseventhbook andaseparatenovel withafreenovella].each do |bad_lower_a|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_lower_a}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_audio_req), bad_lower_a
      assert_equal false, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], bad_lower_a
    end
    %w[AndersenBooks andersenbooks WitherspoonBooks witherspoonbooks].each do |ok_group|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{ok_group}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, plain_audio_req), ok_group
      assert_equal true, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], ok_group
    end

    discworld2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    discworld2_req = Request.create!(book: discworld2, user: @user, status: :pending, language: "en")
    %w[
      DiscworldVikingIVMort
      DiscworldVintageIVMort
      DiscworldVikingFourMort
      DiscworldVikingIV
      DiscworldPenguin04Retail
      DiscworldGollancz04Retail
      DiscworldOrbit04EPUB
      DiscworldRandomHouse04
      DiscworldHarperCollins04
    ].each do |bad_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, discworld2_req), bad_dw2
      assert_equal false, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], bad_dw2
    end
    %w[
      Discworld02VikingPress
      DiscworldPenguin02Retail
      DiscworldGollancz02Retail
      DiscworldPenguin02
      DiscworldPenguin2024
      DiscworldPenguinRev2
      DiscworldPenguin2ndEdition
    ].each do |ok_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld2_req), ok_dw2
      assert_equal true, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], ok_dw2
    end
    discworld2_audio = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :audiobook)
    discworld2_audio_req = Request.create!(book: discworld2_audio, user: @user, status: :pending, language: "en")
    ok_dw2_bitrate = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English M4B-DiscworldPenguin128kbps-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_dw2_bitrate, discworld2_audio_req)
    assert_equal true, ReleaseScorer.score(ok_dw2_bitrate, discworld2_audio_req).breakdown[:auto_select_allowed]

    %w[
      Otherworld01Bitten
      GracelingRealm03Bitterblue
      Discworld04BitterSeeds
      Discworld0004Mort
      Discworld0014Mort
      Discworld104Mort
      DiscworldIVMort
      DiscworldIVSmallGods
    ].each do |bad_sparse|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{bad_sparse}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_ebook_req), bad_sparse
      assert_equal false, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], bad_sparse
    end
    %w[NODE1 SAGA2 DiscworldVIETNAMESE DiscworldIVory DiscworldVIdeo].each do |ok_sparse|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_sparse}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, plain_ebook_req), ok_sparse
      assert_equal true, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], ok_sparse
    end

    prefix_checks = {}
    [ 16, 32, 64 ].each do |count|
      groups = (1..count).map { "EPUB-Discworld01" }.join(" ")
      series_list = [ "Discworld" ] + (1..count).map { |i| "Chronicle#{i}" }
      res = SearchResult.new(
        title: "Terry Pratchett - The Colour of Magic English #{groups}",
        seeders: 25,
        provider_payload: { "series" => series_list }
      )
      scorer = ReleaseScorer.new(res, plain_ebook_req)
      built_hash, = scorer.send(:compact_corroborated_series_index)
      hash_reads = 0
      tp_read = TracePoint.new(:c_call) do |tp|
        hash_reads += 1 if tp.self.equal?(built_hash) && %i[[] key?].include?(tp.method_id)
      end
      begin
        tp_read.enable
        scorer.score
      ensure
        tp_read.disable
      end
      assert_operator hash_reads, :>=, count, "count=#{count} hash_reads=#{hash_reads}"
      prefix_checks[count] = hash_reads
    end
    assert_operator prefix_checks[64], :<=, prefix_checks[16] * 5, prefix_checks.inspect
    assert_operator prefix_checks[64], :<=, 64 * 6, prefix_checks.inspect
  end

  test "preserves derivative warnings on matching imprint numbers, combined terminal one-file metadata, distinct revisions, imprint alpha conflicts, multiword sparse roman, first-cap article works, abbreviated author continuations, plus/y/e narrator splits, and linear span/suffix/coauthor lookups" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    discworld2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    discworld2_req = Request.create!(book: discworld2, user: @user, status: :pending, language: "en")
    %w[
      DiscworldSummary02
      DiscworldWorkbook02
      DiscworldStudyGuide02
      DiscworldSample02
      DiscworldAbridged02Retail
      DiscworldAdaptation02
      DiscworldGraphicNovel02
      DiscworldDover04
      DiscworldDover04Retail
      DiscworldTor4
      DiscworldHarper4Retail
      DiscworldPenguinIV
      DiscworldPenguinFour
      DiscworldPenguinIVMort
      DiscworldPenguinFourMort
      DiscworldOrbitIVMort
      DiscworldGollanczIVMort
      DiscworldRandomHouseIV
      DiscworldHarperCollinsIV
    ].each do |bad_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, discworld2_req), bad_dw2
      assert_equal false, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], bad_dw2
    end
    %w[
      DiscworldPenguin02Retail
      DiscworldPenguinRev2
      DiscworldPenguin2024
      DiscworldPenguin2ndEdition
      DiscworldPenguinII
      DiscworldPenguinIVory
      DiscworldPenguinVIdeo
    ].each do |ok_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld2_req), ok_dw2
      assert_equal true, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], ok_dw2
    end

    plain_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    plain_audio_req = Request.create!(book: plain_audio, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic English M4B-NODE 1 file [ZIP]",
      "Terry Pratchett - The Colour of Magic English M4B-NODE 1 file (2024) 128 kbps",
      "Terry Pratchett - The Colour of Magic English M4B-NODE 1 file 128 kbps (2024)",
      "Terry Pratchett - The Colour of Magic English M4B-NODE 1 file [2024] 128 kbps"
    ].each do |ok_one_file|
      res = SearchResult.new(title: ok_one_file, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, plain_audio_req), ok_one_file
      assert_equal true, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], ok_one_file
    end

    plain_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    plain_ebook_req = Request.create!(book: plain_ebook, user: @user, status: :pending, language: "en")
    %w[
      GracelingRealmIIIBitterblue
      HarryPotterIVGobletOfFire
      TheExpanseIIICalibansWar
      WheelOfTimeIVShadowRising
      DiscWorldIVMort
      DiscworldIVUpInArms
    ].each do |bad_roman|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{bad_roman}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_ebook_req), bad_roman
      assert_equal false, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], bad_roman
    end

    %w[Andafinalstory AndafinalStory Withafreenovella WithafreeNovella].each do |bad_cap|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_cap}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_audio_req), bad_cap
      assert_equal false, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], bad_cap
    end

    [
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods - T. Pratchett English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods, T. Pratchett English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Small Gods; T. Pratchett English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods, T. Pratchett, 75th Anniversary Edition) English EPUB"
    ].each do |bad_abbrev|
      res = SearchResult.new(title: bad_abbrev, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_ebook_req), bad_abbrev
      assert_equal false, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], bad_abbrev
    end

    np2_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    np2_req = Request.create!(book: np2_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer plus Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.plus.Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer-plus-Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.y.Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.e.Small Gods) English M4B-NODE-xpost.zip"
    ].each do |bad_plus|
      res = SearchResult.new(title: bad_plus, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np2_req), bad_plus
      assert_equal false, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], bad_plus
    end
    ok_ae = SearchResult.new(title: "Terry Pratchett - The Colour of Magic (Read by a.e. Smith) English M4B-NODE-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_ae, plain_audio_req)
    assert_equal true, ReleaseScorer.score(ok_ae, plain_audio_req).breakdown[:auto_select_allowed]

    np1_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer", book_type: :audiobook)
    np1_req = Request.create!(book: np1_book, user: @user, status: :pending, language: "en")
    sm_overlaps = 0
    tp_sm = TracePoint.new(:call) do |tp|
      sm_overlaps += 1 if tp.defined_class == SequenceMarker.singleton_class && tp.method_id == :spans_overlap?
    end
    tp_sm.enable do
      ReleaseScorer.score(SearchResult.new(title: "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Jim Dale) #{'Terry Pratchett The Colour of Magic ' * 64}English M4B", seeders: 25), np1_req)
      ReleaseScorer.score(SearchResult.new(title: "Terry Pratchett - The Colour of Magic #{'The Colour of Magic 1 file ' * 64}English M4B", seeders: 25), plain_audio_req)
    end
    assert_equal 0, sm_overlaps

    term_calls = 0
    tp_term = TracePoint.new(:call) do |tp|
      term_calls += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :terminal_one_file_metadata_start
    end
    tp_term.enable do
      ReleaseScorer.score(SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B #{'(1 file) ' * 64}", seeders: 25), plain_audio_req)
    end
    assert_operator term_calls, :<=, 2

    coauthors = (1..64).map { |i| "Writer a#{format('%02d', i)}" }.join(" and ")
    coauthor_book = Book.create!(title: "The Colour of Magic", author: coauthors, book_type: :audiobook)
    coauthor_req = Request.create!(book: coauthor_book, user: @user, status: :pending, language: "en")
    in_am = 0
    arr_inc = 0
    tp_am_in = TracePoint.new(:call) { |tp| in_am += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :author_matches_segment? }
    tp_am_out = TracePoint.new(:return) { |tp| in_am -= 1 if tp.defined_class == ReleaseScorer && tp.method_id == :author_matches_segment? }
    tp_arr = TracePoint.new(:c_call) { |tp| arr_inc += 1 if in_am.positive? && tp.defined_class == Array && tp.method_id == :include? }
    begin
      tp_am_in.enable
      tp_am_out.enable
      tp_arr.enable
      ReleaseScorer.score(SearchResult.new(title: "#{coauthors} - The Colour of Magic #{'(Read by Nigel Planer) ' * 64}English M4B", seeders: 25), coauthor_req)
    ensure
      tp_arr.disable
      tp_am_out.disable
      tp_am_in.disable
    end
    assert_equal 0, arr_inc
  end

  test "handles multibyte bitrate separators, pre-1800 years and tab/wide spacing in terminal one-file tags, uniform-case derivative imprints, extended imprint boundaries, article-led sparse roman titles, field-separated abbreviated authors, extra narrator additions, singular volume/part/adventure works, and indexed abbreviation/alias dedup" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    plain_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    plain_audio_req = Request.create!(book: plain_audio, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic English M4B \u2014128 kbps",
      "Terry Pratchett - The Colour of Magic English M4B \u2013128kbps",
      "Terry Pratchett - The Colour of Magic English M4B \u2022128 kbps",
      "Terry Pratchett - The Colour of Magic English M4B \u2014128 kbps (2024)",
      "Terry Pratchett - The Colour of Magic English M4B 1 file \u2014128 kbps"
    ].each do |ok_utf8|
      res = SearchResult.new(title: ok_utf8, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, plain_audio_req), ok_utf8
      assert_equal true, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], ok_utf8
    end

    hamlet = Book.create!(title: "Hamlet", author: "William Shakespeare", book_type: :audiobook)
    hamlet_req = Request.create!(book: hamlet, user: @user, status: :pending, language: "en")
    [
      "William Shakespeare - Hamlet English M4B-NODE 1 file (1603)",
      "William Shakespeare - Hamlet English M4B-NODE 1 file (1799)",
      "William Shakespeare - Hamlet English M4B-NODE 1 file 128\tkbps",
      "William Shakespeare - Hamlet English M4B-NODE 1 file 128          kbps"
    ].each do |ok_hamlet|
      res = SearchResult.new(title: ok_hamlet, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, hamlet_req), ok_hamlet
      assert_equal true, ReleaseScorer.score(res, hamlet_req).breakdown[:auto_select_allowed], ok_hamlet
    end

    discworld2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    discworld2_req = Request.create!(book: discworld2, user: @user, status: :pending, language: "en")
    %w[
      discworldsample02
      DISCWORLDSAMPLE02
      discworldsample02retail
      discworldanalysis02
      discworldguide02
      DiscworldPenguinIV2024
      DiscworldPenguinFour2024
      DiscworldHarperCollinsIV2024
      DiscworldPenguinIV2020Retail
      DiscworldPenguinFourMort2024
      DiscworldPenguinV
      DiscworldPenguinI
      DiscworldTorX
      DiscworldRandomHouseV
      DiscworldBBCIVMort
      DiscworldBBCFourMort
      DiscworldDK04Retail
      DiscworldDKIVMort
    ].each do |bad_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, discworld2_req), bad_dw2
      assert_equal false, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], bad_dw2
    end
    %w[DiscworldPenguin02Retail DiscworldPenguinII2024 DiscworldPenguinRev2].each do |ok_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld2_req), ok_dw2
      assert_equal true, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], ok_dw2
    end

    plain_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    plain_ebook_req = Request.create!(book: plain_ebook, user: @user, status: :pending, language: "en")
    %w[WheelOfTimeVIIACrownOfSwords DiscworldXXXIIIAHatFullOfSky TheLordOfTheRingsIITwoTowers].each do |bad_sparse_roman|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{bad_sparse_roman}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_ebook_req), bad_sparse_roman
      assert_equal false, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], bad_sparse_roman
    end

    [ "|", "/", ":", "\u2022" ].each do |sep|
      bad_sep = "Terry Pratchett - The Colour of Magic Illustrated by Small Gods - T. Pratchett #{sep} English EPUB"
      res = SearchResult.new(title: bad_sep, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_ebook_req), bad_sep
      assert_equal false, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], bad_sep
    end

    np2_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    np2_req = Request.create!(book: np2_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.with.Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer-with-Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer featuring Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer feat. Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer alongside Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.y. Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.e Small Gods) English M4B-NODE-xpost.zip"
    ].each do |bad_narr_add|
      res = SearchResult.new(title: bad_narr_add, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np2_req), bad_narr_add
      assert_equal false, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], bad_narr_add
    end

    %w[AndASecondVolume AndAThirdVolume AndASecondPart WithASecondPart AndAFinalPart AndASecondVolumeRetail AndAnotherAdventure].each do |bad_singular|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_singular}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_audio_req), bad_singular
      assert_equal false, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], bad_singular
    end

    coauthors = (1..64).map { |i| "Writer p#{format('%02d', i)}" }.join(" and ")
    coauthor_eb = Book.create!(title: "The Colour of Magic", author: coauthors, book_type: :ebook)
    coauthor_eb_req = Request.create!(book: coauthor_eb, user: @user, status: :pending, language: "en")
    in_abbrev = 0
    init_calls = 0
    tp_ab_in = TracePoint.new(:call) do |tp|
      in_abbrev += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :abbreviated_author_matches_segment?
      init_calls += 1 if in_abbrev.positive? && tp.defined_class == ReleaseScorer && tp.method_id == :initial_credit_byte_spans
    end
    tp_ab_out = TracePoint.new(:return) { |tp| in_abbrev -= 1 if tp.defined_class == ReleaseScorer && tp.method_id == :abbreviated_author_matches_segment? }
    begin
      tp_ab_in.enable
      tp_ab_out.enable
      ReleaseScorer.score(SearchResult.new(title: "#{coauthors} - The Colour of Magic #{'(Illustrated by Alan Lee, 1st Edition) ' * 64}English EPUB", seeders: 25), coauthor_eb_req)
    ensure
      tp_ab_out.disable
      tp_ab_in.disable
    end
    assert_equal 0, init_calls

    aliases = (1..64).map { |i| "Discworld / Series p#{format('%02d', i)}" }
    in_rec = 0
    set_adds = 0
    tp_rec_in = TracePoint.new(:call) { |tp| in_rec += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :record_compact_series_observation }
    tp_rec_out = TracePoint.new(:return) { |tp| in_rec -= 1 if tp.defined_class == ReleaseScorer && tp.method_id == :record_compact_series_observation }
    tp_set = TracePoint.new(:call) { |tp| set_adds += 1 if in_rec.positive? && tp.defined_class == Set && %i[add <<].include?(tp.method_id) }
    begin
      tp_rec_in.enable
      tp_rec_out.enable
      tp_set.enable
      ReleaseScorer.score(SearchResult.new(title: "Terry Pratchett - The Colour of Magic English #{'EPUB-Discworld01 ' * 64}", seeders: 25, provider_payload: { "series" => aliases }), plain_ebook_req)
    ensure
      tp_set.disable
      tp_rec_out.disable
      tp_rec_in.disable
    end
    assert_operator set_adds, :>=, 64
    assert_operator set_adds, :<=, 200
  end

  test "guards utf8 s-ending one-file tails, post-year imprints, joined author initials, v/x/xl roman groups, lowercase derivative alpha warnings, ft/including narrator splits, singular work/mystery/chronicle additions, unicode/wide-space one-file tails, shared-surname o1 abbreviations, and memoized series positions" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    plain_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    plain_audio_req = Request.create!(book: plain_audio, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic English M4B 1 file fran\u00E7ais",
      "Terry Pratchett - The Colour of Magic English M4B 1 file \u2014CDs",
      "Terry Pratchett - The Colour of Magic English M4B 1 file \u2014US",
      "Terry Pratchett - The Colour of Magic English M4B 1 file \u2014ES (2024)"
    ].each do |utf8_s_title|
      res = SearchResult.new(title: utf8_s_title, seeders: 25)
      score = ReleaseScorer.score(res, plain_audio_req)
      assert_operator score.total, :>=, 0, utf8_s_title
    end

    discworld2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    discworld2_req = Request.create!(book: discworld2, user: @user, status: :pending, language: "en")
    %w[
      Discworld2024Penguin04
      Discworld2024PenguinIV
      Discworld2024PenguinFour
      Discworld2024PenguinIVMort
      Discworld2024Tor4
      Discworld2024Dover04Retail
      DiscworldBBCVSourcery
      DiscworldBBCXMovingPictures
      DiscworldBBCV
      DiscworldBBCX
      DiscworldDKV
      DiscworldBBCIVACrown
      discworldsampleii
      discworldsampletwo
      discworldsampleiv
      discworldguidefour
    ].each do |bad_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, discworld2_req), bad_dw2
      assert_equal false, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], bad_dw2
    end
    %w[Discworld2024Penguin02 DiscworldPenguinRev2].each do |ok_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, discworld2_req), ok_dw2
      assert_equal true, ReleaseScorer.score(res, discworld2_req).breakdown[:auto_select_allowed], ok_dw2
    end

    hp_book = Book.create!(title: "Harry Potter", author: "Joanne Kathleen Rowling", book_type: :ebook)
    hp_req = Request.create!(book: hp_book, user: @user, status: :pending, language: "en")
    [
      "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - JK Rowling English EPUB",
      "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - JK.Rowling English EPUB",
      "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - JKRowling English EPUB"
    ].each do |bad_jk|
      res = SearchResult.new(title: bad_jk, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, hp_req), bad_jk
      assert_equal false, ReleaseScorer.score(res, hp_req).breakdown[:auto_select_allowed], bad_jk
    end

    plain_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    plain_ebook_req = Request.create!(book: plain_ebook, user: @user, status: :pending, language: "en")
    tp_compact = SearchResult.new(title: "Terry Pratchett - The Colour of Magic Illustrated by Small Gods - TPratchett English EPUB", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(tp_compact, plain_ebook_req)
    assert_equal false, ReleaseScorer.score(tp_compact, plain_ebook_req).breakdown[:auto_select_allowed]

    %w[DiscworldVSourcery DiscworldXMovingPictures DiscworldXLRaisingSteam].each do |bad_vx|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{bad_vx}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_ebook_req), bad_vx
      assert_equal false, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], bad_vx
    end
    %w[DiscworldIVory DiscworldVIdeo DiscworldVIETNAMESE].each do |ok_vx|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_vx}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, plain_ebook_req), ok_vx
      assert_equal true, ReleaseScorer.score(res, plain_ebook_req).breakdown[:auto_select_allowed], ok_vx
    end

    np2_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    np2_req = Request.create!(book: np2_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer ft. Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.ft.Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer including Small Gods) English M4B-NODE-xpost.zip"
    ].each do |bad_ft|
      res = SearchResult.new(title: bad_ft, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np2_req), bad_ft
      assert_equal false, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], bad_ft
    end
    ok_ft = SearchResult.new(title: "Terry Pratchett - The Colour of Magic (Read by Nigel Planer ft. Stephen Briggs) English M4B-NODE-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_ft, np2_req)
    assert_equal true, ReleaseScorer.score(ok_ft, np2_req).breakdown[:auto_select_allowed]

    %w[AndAnotherWork AndASecondWork WithASecondWork AndASecondMystery AndASecondChronicle].each do |bad_work|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_work}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_audio_req), bad_work
      assert_equal false, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], bad_work
    end

    hamlet = Book.create!(title: "Hamlet", author: "William Shakespeare", book_type: :audiobook)
    hamlet_req = Request.create!(book: hamlet, user: @user, status: :pending, language: "en")
    [
      "William Shakespeare - Hamlet English M4B-NODE 1 file (\u0661\u0666\u0660\u0663)",
      "William Shakespeare - Hamlet English M4B-NODE 1 file (\u0662\u0660\u0662\u0664)",
      "William Shakespeare - Hamlet English M4B-NODE 1 file \u0661\u0662\u0668 kbps",
      "William Shakespeare - Hamlet English M4B-NODE 1 file 128#{' ' * 89}kbps",
      "William Shakespeare - Hamlet English M4B-NODE 1 file 128#{' ' * 150}kbps"
    ].each do |ok_hamlet_uni|
      res = SearchResult.new(title: ok_hamlet_uni, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, hamlet_req), ok_hamlet_uni
      assert_equal true, ReleaseScorer.score(res, hamlet_req).breakdown[:auto_select_allowed], ok_hamlet_uni
    end

    shared_coauthors = (1..64).map { |i| "Williamp#{format('%02d', i)} Smith" }.join(" and ")
    shared_book = Book.create!(title: "The Colour of Magic", author: shared_coauthors, book_type: :ebook)
    shared_req = Request.create!(book: shared_book, user: @user, status: :pending, language: "en")
    in_abbrev = 0
    set_checks = 0
    tp_ab_in = TracePoint.new(:call) { |tp| in_abbrev += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :abbreviated_author_matches_segment? }
    tp_ab_out = TracePoint.new(:return) { |tp| in_abbrev -= 1 if tp.defined_class == ReleaseScorer && tp.method_id == :abbreviated_author_matches_segment? }
    tp_set_inc = TracePoint.new(:call) { |tp| set_checks += 1 if in_abbrev.positive? && tp.defined_class == Set && tp.method_id == :include? }
    begin
      tp_ab_in.enable
      tp_ab_out.enable
      tp_set_inc.enable
      ReleaseScorer.score(SearchResult.new(title: "#{shared_coauthors} - The Colour of Magic #{'(Illustrated by Alan Lee, Z. Smith) ' * 64}English EPUB", seeders: 25), shared_req)
    ensure
      tp_set_inc.disable
      tp_ab_out.disable
      tp_ab_in.disable
    end
    assert_operator set_checks, :>=, 64
    assert_operator set_checks, :<=, 256

    long_pos_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "#{'0' * 64}1", book_type: :ebook)
    long_pos_req = Request.create!(book: long_pos_book, user: @user, status: :pending, language: "en")
    pos_calls = 0
    tp_pos = TracePoint.new(:call) { |tp| pos_calls += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :compute_recorded_series_position_tuple }
    tp_pos.enable do
      ReleaseScorer.score(SearchResult.new(title: "Terry Pratchett - The Colour of Magic English #{'EPUB-Discworld01 ' * 64}", seeders: 25), long_pos_req)
    end
    assert_equal 1, pos_calls
  end

  test "preserves matching acronym roman volumes while catching metadata-before-year imprints, mixed-boundary initials, roman I titles, narrator intro clauses, writing/serial/text additions, and o1 trailer author normalization" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    mort4 = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort4_req = Request.create!(book: mort4, user: @user, status: :pending, language: "en")
    %w[DiscworldBBCIV DiscworldBBCIVMort DiscworldDKIVRetail].each do |ok_mort|
      res = SearchResult.new(title: "Terry Pratchett - Mort English EPUB-#{ok_mort}", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, mort4_req), ok_mort
      assert_equal true, ReleaseScorer.score(res, mort4_req).breakdown[:auto_select_allowed], ok_mort
    end
    bad_mort_v = SearchResult.new(title: "Terry Pratchett - Mort English EPUB-DiscworldBBCV", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(bad_mort_v, mort4_req)
    assert_equal false, ReleaseScorer.score(bad_mort_v, mort4_req).breakdown[:auto_select_allowed]

    eric9 = Book.create!(title: "Eric", author: "Terry Pratchett", series: "Discworld", series_position: "9", book_type: :ebook)
    eric9_req = Request.create!(book: eric9, user: @user, status: :pending, language: "en")
    %w[DiscworldBBCIX DiscworldBBCIXEric].each do |ok_eric|
      res = SearchResult.new(title: "Terry Pratchett - Eric English EPUB-#{ok_eric}", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, eric9_req), ok_eric
      assert_equal true, ReleaseScorer.score(res, eric9_req).breakdown[:auto_select_allowed], ok_eric
    end

    hog20 = Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :ebook)
    hog20_req = Request.create!(book: hog20, user: @user, status: :pending, language: "en")
    ok_hog = SearchResult.new(title: "Terry Pratchett - Hogfather English EPUB-DiscworldBBCXX", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_hog, hog20_req)
    assert_equal true, ReleaseScorer.score(ok_hog, hog20_req).breakdown[:auto_select_allowed]

    er3 = Book.create!(title: "Equal Rites", author: "Terry Pratchett", series: "Discworld", series_position: "3", book_type: :ebook)
    er3_req = Request.create!(book: er3, user: @user, status: :pending, language: "en")
    ok_er3 = SearchResult.new(title: "Terry Pratchett - Equal Rites English EPUB-DiscworldBBCIII", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_er3, er3_req)
    assert_equal true, ReleaseScorer.score(ok_er3, er3_req).breakdown[:auto_select_allowed]

    dw2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    dw2_req = Request.create!(book: dw2, user: @user, status: :pending, language: "en")
    %w[
      DiscworldRetail2024Penguin04
      DiscworldRetail2024Tor04
      DiscworldEN2024Tor4
      DiscworldEN2024BBCV
      DiscworldRetail2024sampleii
      discworldretail2024guidefour
      DiscworldBBCITheColourOfMagic
    ].each do |bad_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, dw2_req), bad_dw2
      assert_equal false, ReleaseScorer.score(res, dw2_req).breakdown[:auto_select_allowed], bad_dw2
    end
    %w[DiscworldRetail2024Penguin02 DiscworldBBCII].each do |ok_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, dw2_req), ok_dw2
      assert_equal true, ReleaseScorer.score(res, dw2_req).breakdown[:auto_select_allowed], ok_dw2
    end

    hp_book = Book.create!(title: "Harry Potter", author: "Joanne Kathleen Rowling", book_type: :ebook)
    hp_req = Request.create!(book: hp_book, user: @user, status: :pending, language: "en")
    bad_jkr = SearchResult.new(title: "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - J.KRowling English EPUB", seeders: 25)
    assert_equal true, ReleaseScorer.extra_title_words?(bad_jkr, hp_req)
    assert_equal false, ReleaseScorer.score(bad_jkr, hp_req).breakdown[:auto_select_allowed]

    got_book = Book.create!(title: "A Game of Thrones", author: "George Raymond Richard Martin", book_type: :ebook)
    got_req = Request.create!(book: got_book, user: @user, status: :pending, language: "en")
    [ "G. RR Martin", "G.RR.Martin", "GR.R.Martin", "G.R.RMartin" ].each do |abbr|
      bad_grrm = SearchResult.new(title: "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - #{abbr} English EPUB", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(bad_grrm, got_req), abbr
      assert_equal false, ReleaseScorer.score(bad_grrm, got_req).breakdown[:auto_select_allowed], abbr
    end

    sg_book = Book.create!(title: "Small Gods", author: "Terry Pratchett", book_type: :ebook)
    sg_req = Request.create!(book: sg_book, user: @user, status: :pending, language: "en")
    %w[DiscworldITheColourOfMagic WheelOfTimeITheEyeOfTheWorld].each do |bad_i|
      res = SearchResult.new(title: "Terry Pratchett - Small Gods English EPUB-#{bad_i}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, sg_req), bad_i
      assert_equal false, ReleaseScorer.score(res, sg_req).breakdown[:auto_select_allowed], bad_i
    end
    %w[DiscworldIVory DiscworldVIdeo DiscworldIPad DiscworldIPhone].each do |ok_i|
      res = SearchResult.new(title: "Terry Pratchett - Small Gods English EPUB-#{ok_i}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, sg_req), ok_i
      assert_equal true, ReleaseScorer.score(res, sg_req).breakdown[:auto_select_allowed], ok_i
    end

    np2_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    np2_req = Request.create!(book: np2_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer reads Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer presents Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer mit Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer avec Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer con Small Gods) English M4B-NODE-xpost.zip"
    ].each do |bad_clause|
      res = SearchResult.new(title: bad_clause, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np2_req), bad_clause
      assert_equal false, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], bad_clause
    end

    plain_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    plain_audio_req = Request.create!(book: plain_audio, user: @user, status: :pending, language: "en")
    %w[AndAnotherWriting AndASecondWriting PlusAnExtraWriting AndAnotherSerial AndASecondText].each do |bad_writing|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_writing}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, plain_audio_req), bad_writing
      assert_equal false, ReleaseScorer.score(res, plain_audio_req).breakdown[:auto_select_allowed], bad_writing
    end

    coauthors = (1..64).map { |i| "Williamp#{format('%02d', i)} Smith" }.join(" and ")
    coauthor_eb = Book.create!(title: "The Colour of Magic", author: coauthors, book_type: :ebook)
    coauthor_eb_req = Request.create!(book: coauthor_eb, user: @user, status: :pending, language: "en")
    in_trailer = 0
    author_neuts = 0
    tp_t_in = TracePoint.new(:call) { |tp| in_trailer += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :metadata_only_trailer_status }
    tp_t_out = TracePoint.new(:return) { |tp| in_trailer -= 1 if tp.defined_class == ReleaseScorer && tp.method_id == :metadata_only_trailer_status }
    tp_neut = TracePoint.new(:call) do |tp|
      if in_trailer.positive? && tp.defined_class == SequenceMarker.singleton_class && tp.method_id == :neutralize
        author_neuts += 1 if tp.binding.local_variable_get(:text) == coauthors
      end
    end
    begin
      tp_t_in.enable
      tp_t_out.enable
      tp_neut.enable
      ReleaseScorer.score(SearchResult.new(title: "#{coauthors} - The Colour of Magic English EPUB-NODE-xpost.zip #{'[retail] ' * 64}", seeders: 25), coauthor_eb_req)
    ensure
      tp_neut.disable
      tp_t_out.disable
      tp_t_in.disable
    end
    assert_operator author_neuts, :<=, 2
  end

  test "enforces quoted and bracketed author continuations, punctuated narration clauses, acronym roman tails, multi-side year depth, and constant trailer metadata normalization" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    hp_book = Book.create!(title: "Harry Potter", author: "Joanne Kathleen Rowling", book_type: :ebook)
    hp_req = Request.create!(book: hp_book, user: @user, status: :pending, language: "en")
    [
      "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - \"JK Rowling\" English EPUB",
      "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - \"JKRowling\" English EPUB",
      "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - \u2018JK Rowling\u2019 English EPUB",
      "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - (JK Rowling) English EPUB",
      "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - [JK Rowling] English EPUB"
    ].each do |bad_title|
      res = SearchResult.new(title: bad_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, hp_req), bad_title
      assert_equal false, ReleaseScorer.score(res, hp_req).breakdown[:auto_select_allowed], bad_title
    end

    got_book = Book.create!(title: "A Game of Thrones", author: "George Raymond Richard Martin", book_type: :ebook)
    got_req = Request.create!(book: got_book, user: @user, status: :pending, language: "en")
    [
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - \"GRR Martin\" English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - (George Raymond Richard Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - [GRR Martin] English EPUB"
    ].each do |bad_title|
      res = SearchResult.new(title: bad_title, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, got_req), bad_title
      assert_equal false, ReleaseScorer.score(res, got_req).breakdown[:auto_select_allowed], bad_title
    end
    [
      "George Raymond Richard Martin - A Game of Thrones Illustrated by John Howe - (2024) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by John Howe - [retail] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by John Howe - (75th Anniversary Edition) English EPUB"
    ].each do |ok_title|
      res = SearchResult.new(title: ok_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, got_req), ok_title
      assert_equal true, ReleaseScorer.score(res, got_req).breakdown[:auto_select_allowed], ok_title
    end

    np2_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    np2_req = Request.create!(book: np2_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel.Planer.reads.Small.Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer reads-Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer performs.Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: reading Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: narrating Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer com Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer met Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer med Small Gods) English M4B-NODE-xpost.zip"
    ].each do |bad_clause|
      res = SearchResult.new(title: bad_clause, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np2_req), bad_clause
      assert_equal false, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], bad_clause
    end
    [
      "Terry Pratchett - The Colour of Magic (Read by Anthony Read) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer com Stephen Briggs) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer met Stephen Briggs) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer med Stephen Briggs) English M4B-NODE-xpost.zip"
    ].each do |ok_clause|
      res = SearchResult.new(title: ok_clause, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, np2_req), ok_clause
      assert_equal true, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], ok_clause
    end

    dw2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    dw2_req = Request.create!(book: dw2, user: @user, status: :pending, language: "en")
    %w[
      DiscworldBBCIVEPUB
      DiscworldBBCIVRETAIL
      DiscworldBBCIXEPUB
      DiscworldBBCI
      DiscworldDKI
      DiscworldBBCIEN
      DiscworldEN2024RetailBBCIVMort
      DiscworldEN2024RetailBBCV
      DiscworldEN2024RetailDKIV
      DiscworldRetail2024EnglishBBCV
    ].each do |bad_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, dw2_req), bad_dw2
      assert_equal false, ReleaseScorer.score(res, dw2_req).breakdown[:auto_select_allowed], bad_dw2
    end
    %w[DiscworldEN2024RetailBBCII DiscworldAPI DiscworldAPIEPUB].each do |ok_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, dw2_req), ok_dw2
      assert_equal true, ReleaseScorer.score(res, dw2_req).breakdown[:auto_select_allowed], ok_dw2
    end

    mort4 = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort4_req = Request.create!(book: mort4, user: @user, status: :pending, language: "en")
    mort_ok = SearchResult.new(title: "Terry Pratchett - Mort English EPUB-DiscworldBBCIVEPUB-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(mort_ok, mort4_req)
    assert_equal true, ReleaseScorer.score(mort_ok, mort4_req).breakdown[:auto_select_allowed]

    com1 = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    com1_req = Request.create!(book: com1, user: @user, status: :pending, language: "en")
    %w[DiscworldBBCI DiscworldBBCIEN].each do |ok_com1|
      res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-#{ok_com1}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, com1_req), ok_com1
      assert_equal true, ReleaseScorer.score(res, com1_req).breakdown[:auto_select_allowed], ok_com1
    end

    sg_book = Book.create!(title: "Small Gods", author: "Terry Pratchett", book_type: :ebook)
    sg_req = Request.create!(book: sg_book, user: @user, status: :pending, language: "en")
    %w[
      DiscworldBBCIVMort
      DiscworldDKIVMort
      DiscworldBBCIIIEqualRites
      DiscworldBBCITheColourOfMagic
    ].each do |bad_sg|
      res = SearchResult.new(title: "Terry Pratchett - Small Gods English EPUB-#{bad_sg}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, sg_req), bad_sg
      assert_equal false, ReleaseScorer.score(res, sg_req).breakdown[:auto_select_allowed], bad_sg
    end
    %w[
      DiscworldIVory
      DiscworldVIdeo
      DiscworldIPad
      DiscworldIPhone
      DiscworldBBCIVory
      DiscworldBBCVIdeo
      DiscworldBBCIPad
      DiscworldBBCIPhone
    ].each do |ok_sg|
      res = SearchResult.new(title: "Terry Pratchett - Small Gods English EPUB-#{ok_sg}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, sg_req), ok_sg
      assert_equal true, ReleaseScorer.score(res, sg_req).breakdown[:auto_select_allowed], ok_sg
    end

    long_series = (0...64).map { |i| "World#{(97 + i / 26).chr}#{(97 + i % 26).chr}" }.join(" ")
    long_series_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: long_series, series_position: "1", book_type: :ebook)
    long_series_req = Request.create!(book: long_series_book, user: @user, status: :pending, language: "en")
    in_trailer = 0
    series_neuts = 0
    series_seg_visits = 0
    tp_s_in = TracePoint.new(:call) { |tp| in_trailer += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :metadata_only_trailer_status }
    tp_s_out = TracePoint.new(:return) { |tp| in_trailer -= 1 if tp.defined_class == ReleaseScorer && tp.method_id == :metadata_only_trailer_status }
    tp_s_work = TracePoint.new(:call) do |tp|
      next unless in_trailer.positive?

      if tp.defined_class == ReleaseScorer && tp.method_id == :normalize_recorded_series_roman_one
        series_seg_visits += 1
      elsif tp.defined_class == SequenceMarker.singleton_class && tp.method_id == :neutralize
        series_neuts += 1 if tp.binding.local_variable_get(:text).to_s.include?(long_series)
      end
    end
    begin
      tp_s_in.enable
      tp_s_out.enable
      tp_s_work.enable
      series_score = ReleaseScorer.score(SearchResult.new(title: "Terry Pratchett - The Colour of Magic English EPUB-NODE-xpost.zip #{'[retail] ' * 64}", seeders: 25), long_series_req)
      assert_equal true, series_score.breakdown[:auto_select_allowed]
    ensure
      tp_s_work.disable
      tp_s_out.disable
      tp_s_in.disable
    end
    assert_operator series_seg_visits, :>=, 64
    assert_operator series_neuts, :<=, 4

    long_title = (0...64).map { |i| "Tale#{(97 + i / 26).chr}#{(97 + i % 26).chr}" }.join(" ")
    long_title_book = Book.create!(title: long_title, author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    long_title_req = Request.create!(book: long_title_book, user: @user, status: :pending, language: "en")
    in_trailer = 0
    title_neuts = 0
    title_seg_visits = 0
    tp_t_in = TracePoint.new(:call) { |tp| in_trailer += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :metadata_only_trailer_status }
    tp_t_out = TracePoint.new(:return) { |tp| in_trailer -= 1 if tp.defined_class == ReleaseScorer && tp.method_id == :metadata_only_trailer_status }
    tp_t_work = TracePoint.new(:call) do |tp|
      next unless in_trailer.positive?

      if tp.defined_class == ReleaseScorer && tp.method_id == :normalize_recorded_series_roman_one
        title_seg_visits += 1
      elsif tp.defined_class == SequenceMarker.singleton_class && tp.method_id == :neutralize
        title_neuts += 1 if tp.binding.local_variable_get(:text).to_s.include?(long_title)
      end
    end
    begin
      tp_t_in.enable
      tp_t_out.enable
      tp_t_work.enable
      title_score = ReleaseScorer.score(SearchResult.new(title: "Terry Pratchett - #{long_title} English EPUB-NODE-xpost.zip #{'[retail] ' * 64}", seeders: 25), long_title_req)
      assert_equal true, title_score.breakdown[:auto_select_allowed]
    ensure
      tp_t_work.disable
      tp_t_out.disable
      tp_t_in.disable
    end
    assert_operator title_seg_visits, :>=, 64
    assert_operator title_neuts, :<=, 2
  end

  test "preserves terminal narrator surnames and matching lowercase Roman formats while rejecting mixed-case metadata conflicts, uppercase metadata imprints, uppercase second titles, bracketed illustrator continuations, past-tense clauses, and repeated audiobook series normalization" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    wok_book = Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook)
    wok_req = Request.create!(book: wok_book, user: @user, status: :pending, language: "en")
    [
      "Brandon Sanderson - The Way of Kings (Read by Kate Reading) English M4B",
      "Brandon Sanderson - The Way of Kings (Narrated by Kate Reading) English M4B",
      "Brandon Sanderson - The Way of Kings (Narrator: Kate Reading) English M4B",
      "Brandon Sanderson - The Way of Kings (Read by Kate.Reading) English M4B",
      "Brandon Sanderson - The Way of Kings (Read by Michael Kramer) English M4B",
      "Brandon Sanderson - The Way of Kings (Read by Anthony Read) English M4B"
    ].each do |ok_narr|
      res = SearchResult.new(title: ok_narr, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, wok_req), ok_narr
      assert_equal true, ReleaseScorer.score(res, wok_req).breakdown[:auto_select_allowed], ok_narr
    end

    mort4 = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort4_req = Request.create!(book: mort4, user: @user, status: :pending, language: "en")
    %w[
      DiscworldBBCIVePub
      DiscworldBBCIVepub
      DiscworldBBCIVEPUB
      DiscworldBBCIVEPub
      DiscworldBBCIVEpub
      DiscworldBBCIVEPUBRetail
      DiscworldBBCIVMORT
    ].each do |ok_mort|
      res = SearchResult.new(title: "Terry Pratchett - Mort English EPUB-#{ok_mort}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, mort4_req), ok_mort
      assert_equal true, ReleaseScorer.score(res, mort4_req).breakdown[:auto_select_allowed], ok_mort
    end

    dw2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    dw2_req = Request.create!(book: dw2, user: @user, status: :pending, language: "en")
    %w[
      DiscworldBBCIVEPub
      DiscworldBBCIVEPUBRetail
      DiscworldBBCIVENRetail
      DiscworldBBCIVRETAILEnglish
      DiscworldBBCIVePub
      DiscworldBBCIVepub
      DiscworldEN2024RETAILBBCIVMort
      DiscworldEN2024RETAILBBCV
      DiscworldRETAILBBCIVMort
      DiscworldRETAILBBCIV
      DiscworldBBCIVMORT
    ].each do |bad_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, dw2_req), bad_dw2
      assert_equal false, ReleaseScorer.score(res, dw2_req).breakdown[:auto_select_allowed], bad_dw2
    end
    %w[DiscworldBBCIIePub DiscworldEN2024RETAILBBCII].each do |ok_dw2|
      res = SearchResult.new(title: "Terry Pratchett - The Light Fantastic English EPUB-#{ok_dw2}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, dw2_req), ok_dw2
      assert_equal true, ReleaseScorer.score(res, dw2_req).breakdown[:auto_select_allowed], ok_dw2
    end

    sg_book = Book.create!(title: "Small Gods", author: "Terry Pratchett", book_type: :ebook)
    sg_req = Request.create!(book: sg_book, user: @user, status: :pending, language: "en")
    %w[DiscworldBBCIVMORT DiscworldBBCIIIEQUALRITES DiscworldBBCIXERIC].each do |bad_sg|
      res = SearchResult.new(title: "Terry Pratchett - Small Gods English EPUB-#{bad_sg}-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, sg_req), bad_sg
      assert_equal false, ReleaseScorer.score(res, sg_req).breakdown[:auto_select_allowed], bad_sg
    end
    %w[DiscworldBBCIVORY DiscworldBBCVIDEO].each do |ok_sg|
      res = SearchResult.new(title: "Terry Pratchett - Small Gods English EPUB-#{ok_sg}-xpost.zip", seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, sg_req), ok_sg
      assert_equal true, ReleaseScorer.score(res, sg_req).breakdown[:auto_select_allowed], ok_sg
    end

    got_book = Book.create!(title: "A Game of Thrones", author: "George Raymond Richard Martin", book_type: :ebook)
    got_req = Request.create!(book: got_book, user: @user, status: :pending, language: "en")
    [
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] [GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones (Illustrated by Fevre Dream) - George Raymond Richard Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - (George Raymond Richard Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream (2024)] [GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream (by George Raymond Richard Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - by GRR Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - [by GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream (2024) - George Raymond Richard Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream 2024 - George Raymond Richard Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - [retail] [GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - GRR Martin! English EPUB"
    ].each do |bad_got|
      res = SearchResult.new(title: bad_got, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, got_req), bad_got
      assert_equal false, ReleaseScorer.score(res, got_req).breakdown[:auto_select_allowed], bad_got
    end
    [
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by John Howe] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones (Illustrated by John Howe) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by John Howe - (2024) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by John Howe - [retail] English EPUB"
    ].each do |ok_got|
      res = SearchResult.new(title: ok_got, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, got_req), ok_got
      assert_equal true, ReleaseScorer.score(res, got_req).breakdown[:auto_select_allowed], ok_got
    end

    np2_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    np2_req = Request.create!(book: np2_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer read Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer performed Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer presented Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer recited Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer told Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer reading Small Gods) English M4B-NODE-xpost.zip"
    ].each do |bad_clause|
      res = SearchResult.new(title: bad_clause, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np2_req), bad_clause
      assert_equal false, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], bad_clause
    end

    long_series = (0...64).map { |i| "World#{(97 + i / 26).chr}#{(97 + i % 26).chr}" }.join(" ")
    audio_series_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer", series: long_series, series_position: "1", book_type: :audiobook)
    audio_series_req = Request.create!(book: audio_series_book, user: @user, status: :pending, language: "en")
    in_trailer = 0
    audio_series_neuts = 0
    bare_name_checks = 0
    tp_a_in = TracePoint.new(:call) { |tp| in_trailer += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :metadata_only_trailer_status }
    tp_a_out = TracePoint.new(:return) { |tp| in_trailer -= 1 if tp.defined_class == ReleaseScorer && tp.method_id == :metadata_only_trailer_status }
    tp_a_work = TracePoint.new(:call) do |tp|
      next unless in_trailer.positive?

      if tp.defined_class == ReleaseScorer && tp.method_id == :plausible_bare_narrator_name?
        bare_name_checks += 1
      elsif tp.defined_class == SequenceMarker.singleton_class && tp.method_id == :neutralize
        audio_series_neuts += 1 if tp.binding.local_variable_get(:text).to_s.include?(long_series)
      end
    end
    begin
      tp_a_in.enable
      tp_a_out.enable
      tp_a_work.enable
      audio_score = ReleaseScorer.score(SearchResult.new(title: "Terry Pratchett - The Colour of Magic English M4B-NODE-xpost.zip #{'[English Retail] ' * 64}", seeders: 25), audio_series_req)
      assert_equal true, audio_score.breakdown[:auto_select_allowed]
    ensure
      tp_a_work.disable
      tp_a_out.disable
      tp_a_in.disable
    end
    assert_operator bare_name_checks, :>=, 64
    assert_operator audio_series_neuts, :<=, 4
  end

  test "guards digit-bearing formats, narrator suffixes, i-leading metadata after roman, uppercase titles with metadata or no imprint, single roman uppercase titles, roman v before years, byline punctuation, unbounded metadata scans, and extra narration clauses" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    lf2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    lf2_req = Request.create!(book: lf2, user: @user, status: :pending, language: "en")
    er3 = Book.create!(title: "Equal Rites", author: "Terry Pratchett", series: "Discworld", series_position: "3", book_type: :ebook)
    er3_req = Request.create!(book: er3, user: @user, status: :pending, language: "en")
    mort4 = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort4_req = Request.create!(book: mort4, user: @user, status: :pending, language: "en")
    src5 = Book.create!(title: "Sourcery", author: "Terry Pratchett", series: "Discworld", series_position: "5", book_type: :ebook)
    src5_req = Request.create!(book: src5, user: @user, status: :pending, language: "en")
    sg0 = Book.create!(title: "Small Gods", author: "Terry Pratchett", book_type: :ebook)
    sg0_req = Request.create!(book: sg0, user: @user, status: :pending, language: "en")

    [
      [ lf2_req, "Terry Pratchett - The Light Fantastic English FB2-DiscworldBBCIVFB2-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English FB2-DiscworldBBCIIIFB2-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English FB2-DiscworldBBCIVfb2-xpost.zip", true ],
      [ er3_req, "Terry Pratchett - Equal Rites English AZW3-DiscworldBBCIVAZW3-xpost.zip", true ],
      [ er3_req, "Terry Pratchett - Equal Rites English AZW3-DiscworldBBCIIAZW3-xpost.zip", true ],
      [ mort4_req, "Terry Pratchett - Mort English FB2-DiscworldBBCIVFB2-xpost.zip", false ],
      [ mort4_req, "Terry Pratchett - Mort English AZW3-DiscworldBBCIVAZW3-xpost.zip", false ],
      [ mort4_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCIIILLUSTRATED-xpost.zip", true ],
      [ mort4_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCIIITALIAN-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVIILLUSTRATED-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIIILLUSTRATED-xpost.zip", false ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIVMORT2024-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIVMORTEN2024-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIVMORTepub-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIIIEQUALRITES2024-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIXERIC2024-xpost.zip", true ],
      [ mort4_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVMORT2024-xpost.zip", false ],
      [ sg0_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIVMORT2024-xpost.zip", true ],
      [ sg0_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIVMORTEN2024-xpost.zip", true ],
      [ sg0_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIVMORTepub-xpost.zip", true ],
      [ sg0_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIIIEQUALRITES2024-xpost.zip", true ],
      [ sg0_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIXERIC2024-xpost.zip", true ],
      [ sg0_req, "Terry Pratchett - Small Gods English EPUB-DiscworldIVMORT-xpost.zip", true ],
      [ sg0_req, "Terry Pratchett - Small Gods English EPUB-DiscworldIIIEQUALRITES-xpost.zip", true ],
      [ sg0_req, "Terry Pratchett - Small Gods English EPUB-DiscworldIXERIC-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVSOURCERY-xpost.zip", true ],
      [ sg0_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCVSOURCERY-xpost.zip", true ],
      [ src5_req, "Terry Pratchett - Sourcery English EPUB-DiscworldBBCVSOURCERY-xpost.zip", false ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCV2024-xpost.zip", true ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCV2024Retail-xpost.zip", true ],
      [ src5_req, "Terry Pratchett - Sourcery English EPUB-DiscworldBBCV2024-xpost.zip", false ],
      [ src5_req, "Terry Pratchett - Sourcery English EPUB-DiscworldBBCV2024Retail-xpost.zip", false ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCV02-xpost.zip", false ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end

    wok_book = Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook)
    wok_req = Request.create!(book: wok_book, user: @user, status: :pending, language: "en")
    [
      "Brandon Sanderson - The Way of Kings (Read by Anthony Read Jr.) English M4B",
      "Brandon Sanderson - The Way of Kings (Read by Anthony Read Jr) English M4B",
      "Brandon Sanderson - The Way of Kings (Read by Anthony Read Sr.) English M4B",
      "Brandon Sanderson - The Way of Kings (Read by Anthony Read III) English M4B",
      "Brandon Sanderson - The Way of Kings (Read by Anthony Read PhD) English M4B",
      "Brandon Sanderson - The Way of Kings (Read by Kate Reading PhD) English M4B"
    ].each do |ok_title|
      res = SearchResult.new(title: ok_title, seeders: 25)
      assert_equal false, ReleaseScorer.extra_title_words?(res, wok_req), ok_title
      assert_equal true, ReleaseScorer.score(res, wok_req).breakdown[:auto_select_allowed], ok_title
    end

    got_book = Book.create!(title: "A Game of Thrones", author: "George Raymond Richard Martin", book_type: :ebook)
    got_req = Request.create!(book: got_book, user: @user, status: :pending, language: "en")
    [
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - by: GRR Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [by: GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - by [GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - by (George Raymond Richard Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - by: George Raymond Richard Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - retail | GRR Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - retail / GRR Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones (Illustrated by Fevre Dream; retail; GRR Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones (Illustrated by Fevre Dream; 2024; GRR Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones (Illustrated by Fevre Dream; 1st Edition; GRR Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones (Illustrated by Fevre Dream; English; GRR Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - (2024) [English] [retail] [EPUB] [GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - (2024) [English] [retail] [EPUB] [GRR Martin] English EPUB"
    ].each do |bad_got|
      res = SearchResult.new(title: bad_got, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, got_req), bad_got
      assert_equal false, ReleaseScorer.score(res, got_req).breakdown[:auto_select_allowed], bad_got
    end
    ok_many_meta = SearchResult.new(title: "George Raymond Richard Martin - A Game of Thrones [Illustrated by John Howe] - (2024) [English] [retail] [EPUB] [Deluxe Edition]", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_many_meta, got_req)
    assert_equal true, ReleaseScorer.score(ok_many_meta, got_req).breakdown[:auto_select_allowed]

    np2_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    np2_req = Request.create!(book: np2_book, user: @user, status: :pending, language: "en")
    [
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer voiced Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer voices Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer voicing Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer recorded Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer retells Small Gods) English M4B-NODE-xpost.zip",
      "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer brings Small Gods) English M4B-NODE-xpost.zip"
    ].each do |bad_clause|
      res = SearchResult.new(title: bad_clause, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, np2_req), bad_clause
      assert_equal false, ReleaseScorer.score(res, np2_req).breakdown[:auto_select_allowed], bad_clause
    end
    ok_np_jr = SearchResult.new(title: "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer Jr.) English M4B-NODE-xpost.zip", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_np_jr, np2_req)
    assert_equal true, ReleaseScorer.score(ok_np_jr, np2_req).breakdown[:auto_select_allowed]
  end

  test "handles m4b/m4a/kf8/cb7 roman formats and year suffixes, direct and vowel-initial single roman titles, narrator suffixes and ambiguous surnames, bounded trie prefix checks with initials, and nested bracketed illustrator continuations" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    lf2_audio = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :audiobook)
    lf2_audio_req = Request.create!(book: lf2_audio, user: @user, status: :pending, language: "en")
    mort4_audio = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :audiobook)
    mort4_audio_req = Request.create!(book: mort4_audio, user: @user, status: :pending, language: "en")
    lf2_ebook = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    lf2_ebook_req = Request.create!(book: lf2_ebook, user: @user, status: :pending, language: "en")
    lf2_comic = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :comicbook)
    lf2_comic_req = Request.create!(book: lf2_comic, user: @user, status: :pending, language: "en")
    er3_ebook = Book.create!(title: "Equal Rites", author: "Terry Pratchett", series: "Discworld", series_position: "3", book_type: :ebook)
    er3_ebook_req = Request.create!(book: er3_ebook, user: @user, status: :pending, language: "en")
    er3_audio = Book.create!(title: "Equal Rites", author: "Terry Pratchett", series: "Discworld", series_position: "3", book_type: :audiobook)
    er3_audio_req = Request.create!(book: er3_audio, user: @user, status: :pending, language: "en")
    mort4_ebook = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort4_ebook_req = Request.create!(book: mort4_ebook, user: @user, status: :pending, language: "en")
    mort4_comic = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :comicbook)
    mort4_comic_req = Request.create!(book: mort4_comic, user: @user, status: :pending, language: "en")
    dw7_comic = Book.create!(title: "Pyramids", author: "Terry Pratchett", series: "Discworld", series_position: "7", book_type: :comicbook)
    dw7_comic_req = Request.create!(book: dw7_comic, user: @user, status: :pending, language: "en")
    dw8_ebook = Book.create!(title: "Guards! Guards!", author: "Terry Pratchett", series: "Discworld", series_position: "8", book_type: :ebook)
    dw8_ebook_req = Request.create!(book: dw8_ebook, user: @user, status: :pending, language: "en")
    sg0_ebook = Book.create!(title: "Small Gods", author: "Terry Pratchett", book_type: :ebook)
    sg0_ebook_req = Request.create!(book: sg0_ebook, user: @user, status: :pending, language: "en")
    hp2_ebook = Book.create!(title: "The Chamber of Secrets", author: "J. K. Rowling", series: "Harry Potter", series_position: "2", book_type: :ebook)
    hp2_ebook_req = Request.create!(book: hp2_ebook, user: @user, status: :pending, language: "en")

    [
      [ lf2_audio_req, "Terry Pratchett - The Light Fantastic English M4B-DiscworldBBCIVM4B-xpost.zip", true ],
      [ lf2_audio_req, "Terry Pratchett - The Light Fantastic English M4B-DiscworldBBCIVM4A-xpost.zip", true ],
      [ lf2_audio_req, "Terry Pratchett - The Light Fantastic English M4B-DiscworldBBCIVM4B2024-xpost.zip", true ],
      [ lf2_audio_req, "Terry Pratchett - The Light Fantastic English M4B-DiscworldBBCVM4B-xpost.zip", true ],
      [ mort4_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBBCIVM4B-xpost.zip", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVKF8-xpost.zip", true ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVKF8Retail-xpost.zip", true ],
      [ mort4_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVKF8-xpost.zip", false ],
      [ lf2_comic_req, "Terry Pratchett - The Light Fantastic English CBZ-DiscworldBBCVCB7-xpost.zip", true ],
      [ lf2_comic_req, "Terry Pratchett - The Light Fantastic English CBZ-DiscworldBBCVCB7Retail-xpost.zip", true ],
      [ mort4_comic_req, "Terry Pratchett - Mort English CBZ-DiscworldBBCIVCB7-xpost.zip", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English FB2-DiscworldBBCIVFB22024-xpost.zip", true ],
      [ er3_ebook_req, "Terry Pratchett - Equal Rites English AZW3-DiscworldBBCIVAZW32024-xpost.zip", true ],
      [ er3_audio_req, "Terry Pratchett - Equal Rites English MP3-DiscworldBBCIVMP32024-xpost.zip", true ],
      [ dw7_comic_req, "Terry Pratchett - Pyramids English CBZ-DiscworldBBCIVCB72024-xpost.zip", true ],
      [ dw8_ebook_req, "Terry Pratchett - Guards! Guards! English EPUB-DiscworldBBCIVKF82024-xpost.zip", true ],
      [ mort4_ebook_req, "Terry Pratchett - Mort English FB2-DiscworldBBCIVFB22024-xpost.zip", false ],
      [ mort4_ebook_req, "Terry Pratchett - Mort English AZW3-DiscworldBBCIVAZW32024-xpost.zip", false ],
      [ mort4_audio_req, "Terry Pratchett - Mort English MP3-DiscworldBBCIVMP32024-xpost.zip", false ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldVSOURCERY-xpost.zip", true ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldVSOURCERY2024-xpost.zip", true ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldITHECOLOUROFMAGIC-xpost.zip", true ],
      [ hp2_ebook_req, "J. K. Rowling - The Chamber of Secrets English EPUB-HarryPotterBBCVORDEROFPHOENIX-xpost.zip", true ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVERIC-xpost.zip", true ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVEQUALRITES-xpost.zip", true ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVEQUALRITES2024-xpost.zip", true ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCVERIC-xpost.zip", true ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCVEQUALRITES-xpost.zip", true ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCVIDEO-xpost.zip", false ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIVORY-xpost.zip", false ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end

    magic_np = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    magic_np_req = Request.create!(book: magic_np, user: @user, status: :pending, language: "en")
    magic_ar = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Anthony Read, Kate Reading", book_type: :audiobook)
    magic_ar_req = Request.create!(book: magic_ar, user: @user, status: :pending, language: "en")
    wok_audio = Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook)
    wok_audio_req = Request.create!(book: wok_audio, user: @user, status: :pending, language: "en")

    [
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer III) English M4B", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer II) English M4B", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer Ph.D.) English M4B", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer M.D.) English M4B", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer 3) English M4B", true ],
      [ magic_ar_req, "Terry Pratchett - The Colour of Magic (Read by Anthony Read III) English M4B", false ],
      [ magic_ar_req, "Terry Pratchett - The Colour of Magic (Read by Kate Reading III) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Anthony Read Ph.D.) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Sung Kang) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Sang Lee) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by David Sung) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Sung-Won Cho) English M4B", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: N. Planer brings Small Gods) English M4B-NODE-xpost.zip", true ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: N Planer brings Small Gods) English M4B-NODE-xpost.zip", true ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: S. Briggs brings Small Gods) English M4B-NODE-xpost.zip", true ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: N. Planer) English M4B-NODE-xpost.zip", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: N. Planer III) English M4B-NODE-xpost.zip", false ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end

    got_book = Book.create!(title: "A Game of Thrones", author: "George Raymond Richard Martin", book_type: :ebook)
    got_req = Request.create!(book: got_book, user: @user, status: :pending, language: "en")
    [
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail; by GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [English; GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail, GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - (retail - GRR Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [by:] [GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [by] [GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [by] (George Raymond Richard Martin) English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - by. [GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - by. [GRR Martin] English EPUB"
    ].each do |bad_got|
      res = SearchResult.new(title: bad_got, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, got_req), bad_got
      assert_equal false, ReleaseScorer.score(res, got_req).breakdown[:auto_select_allowed], bad_got
    end

    checks_by_n = [ 32, 256 ].to_h do |count|
      hyphens = ([ "Alex" ] * count).join("-")
      hyphen_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic (Narrator: #{hyphens} Smith) English M4B", seeders: 25)
      in_prefix = 0
      prefix_set_checks = 0
      tp_p_in = TracePoint.new(:call) { |tp| in_prefix += 1 if tp.defined_class == ReleaseScorer && tp.method_id == :explicit_narrator_has_known_narrator_prefix_with_extra? }
      tp_p_out = TracePoint.new(:return) { |tp| in_prefix -= 1 if tp.defined_class == ReleaseScorer && tp.method_id == :explicit_narrator_has_known_narrator_prefix_with_extra? }
      tp_p_set = TracePoint.new(:call) { |tp| prefix_set_checks += 1 if in_prefix.positive? && tp.defined_class == Set && tp.method_id == :include? }
      begin
        tp_p_in.enable
        tp_p_out.enable
        tp_p_set.enable
        ReleaseScorer.score(hyphen_res, magic_np_req)
      ensure
        tp_p_set.disable
        tp_p_out.disable
        tp_p_in.disable
      end
      [ count, prefix_set_checks ]
    end
    assert_equal checks_by_n[32], checks_by_n[256]
    assert_operator checks_by_n[256], :<=, 32
  end

  test "enforces embedded format medium checks, mononym and compound-surname narrator clauses, multi-narrator suffixes, uppercase v imprints, bounded vf exclusions, nested/tight-dash illustrator continuations, and min in narrator names" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    mort4_ebook = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort4_ebook_req = Request.create!(book: mort4_ebook, user: @user, status: :pending, language: "en")
    mort4_audio = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :audiobook)
    mort4_audio_req = Request.create!(book: mort4_audio, user: @user, status: :pending, language: "en")
    mort4_comic = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :comicbook)
    mort4_comic_req = Request.create!(book: mort4_comic, user: @user, status: :pending, language: "en")
    lf2_ebook = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    lf2_ebook_req = Request.create!(book: lf2_ebook, user: @user, status: :pending, language: "en")
    sg0_ebook = Book.create!(title: "Small Gods", author: "Terry Pratchett", book_type: :ebook)
    sg0_ebook_req = Request.create!(book: sg0_ebook, user: @user, status: :pending, language: "en")

    [
      [ mort4_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVCB72024-xpost.zip", true ],
      [ mort4_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVCB7Retail-xpost.zip", true ],
      [ mort4_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVM4BRetail-xpost.zip", true ],
      [ mort4_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBBCIVKF8Retail-xpost.zip", true ],
      [ mort4_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBBCIVKF82024-xpost.zip", true ],
      [ mort4_comic_req, "Terry Pratchett - Mort English CBZ-DiscworldBBCIVMP32024-xpost.zip", true ],
      [ mort4_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVKF82024-xpost.zip", false ],
      [ mort4_comic_req, "Terry Pratchett - Mort English CBZ-DiscworldBBCIVCB72024-xpost.zip", false ],
      [ mort4_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBBCIVM4B2024-xpost.zip", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVERSOBOOKS", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVERSO", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVOYAGER", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVOYAGERBOOKS", false ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldVERSOBOOKS-xpost.zip", false ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldVOYAGERBOOKS-xpost.zip", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVFEETOFCLAY-xpost.zip", true ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVFEETOFCLAY-xpost.zip", true ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCVFEETOFCLAY-xpost.zip", true ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldVFEETOFCLAY-xpost.zip", true ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVFRANKENSTEIN-xpost.zip", true ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldVFRANKENSTEIN-xpost.zip", true ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end

    magic_sting = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Sting", book_type: :audiobook)
    magic_sting_req = Request.create!(book: magic_sting, user: @user, status: :pending, language: "en")
    magic_nonarr = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    magic_nonarr_req = Request.create!(book: magic_nonarr, user: @user, status: :pending, language: "en")
    magic_np = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    magic_np_req = Request.create!(book: magic_np, user: @user, status: :pending, language: "en")
    magic_ar = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Anthony Read, Kate Reading", book_type: :audiobook)
    magic_ar_req = Request.create!(book: magic_ar, user: @user, status: :pending, language: "en")
    magic_rdn = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Robert De Niro, Stephen Briggs", book_type: :audiobook)
    magic_rdn_req = Request.create!(book: magic_rdn, user: @user, status: :pending, language: "en")
    magic_dvd = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Dick Van Dyke, Stephen Briggs", book_type: :audiobook)
    magic_dvd_req = Request.create!(book: magic_dvd, user: @user, status: :pending, language: "en")
    wok_audio = Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook)
    wok_audio_req = Request.create!(book: wok_audio, user: @user, status: :pending, language: "en")

    [
      [ magic_sting_req, "Terry Pratchett - The Colour of Magic (Narrator: Sting sings Small Gods) English M4B-NODE-xpost.zip", true ],
      [ magic_sting_req, "Terry Pratchett - The Colour of Magic (Narrator: Sting sang Mort) English M4B-NODE-xpost.zip", true ],
      [ magic_sting_req, "Terry Pratchett - The Colour of Magic (Narrator: Sting sings Mort) English M4B-NODE-xpost.zip", true ],
      [ magic_sting_req, "Terry Pratchett - The Colour of Magic (Narrator: Sting) English M4B-NODE-xpost.zip", false ],
      [ magic_nonarr_req, "Terry Pratchett - The Colour of Magic (Narrator: Cher sings Small Gods) English M4B-NODE-xpost.zip", true ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer III and Stephen Briggs) English M4B", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer Ph.D. and Stephen Briggs M.D.) English M4B", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer Jr. and Stephen Briggs) English M4B", false ],
      [ magic_ar_req, "Terry Pratchett - The Colour of Magic (Narrator: Anthony Read III and Kate Reading) English M4B", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer 3 and Stephen Briggs) English M4B", true ],
      [ magic_rdn_req, "Terry Pratchett - The Colour of Magic (Narrator: R. De Niro brings Small Gods) English M4B-NODE-xpost.zip", true ],
      [ magic_rdn_req, "Terry Pratchett - The Colour of Magic (Narrator: R. De Niro brings Mort) English M4B-NODE-xpost.zip", true ],
      [ magic_rdn_req, "Terry Pratchett - The Colour of Magic (Narrator: R. De Niro) English M4B-NODE-xpost.zip", false ],
      [ magic_dvd_req, "Terry Pratchett - The Colour of Magic (Narrator: D. Van Dyke brings Small Gods) English M4B-NODE-xpost.zip", true ],
      [ magic_dvd_req, "Terry Pratchett - The Colour of Magic (Narrator: D. Van Dyke) English M4B-NODE-xpost.zip", false ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: N. Planer-Brings-Small-Gods) English M4B-NODE-xpost.zip", true ],
      [ magic_np_req, "Terry Pratchett - The Colour of Magic (Narrator: N. Planer-brings Small Gods) English M4B-NODE-xpost.zip", true ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Lee Sang-Min) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Lee Sang Min) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Kim Min Sung) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Min Jin Lee) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Min-Young Lee) English M4B", false ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end

    got_book = Book.create!(title: "A Game of Thrones", author: "George Raymond Richard Martin", book_type: :ebook)
    got_req = Request.create!(book: got_book, user: @user, status: :pending, language: "en")
    [
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail; by [GRR Martin]] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail (by GRR Martin)] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [by:] [GRR Martin (2024)] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - (retail [2024]) - by GRR Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail\u2014by GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail-by GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail\u2014George Raymond Richard Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail + by GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail & by GRR Martin] English EPUB"
    ].each do |bad_got|
      res = SearchResult.new(title: bad_got, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, got_req), bad_got
      assert_equal false, ReleaseScorer.score(res, got_req).breakdown[:auto_select_allowed], bad_got
    end
  end

  test "scales illustrator dash splitting linearly, checks embedded formats inside metadata chains, preserves surname punctuation in narrator prefixes, separates lowercase sang clauses from hyphenated names, vetoes malformed/over-depth brackets, splits direct bylines after metadata, and preserves plural/uppercase publisher imprints with years" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    got_book = Book.create!(title: "A Game of Thrones", author: "George Raymond Richard Martin", book_type: :ebook)
    got_req = Request.create!(book: got_book, user: @user, status: :pending, language: "en")
    bytes_by_n = [ 128, 1024 ].to_h do |count|
      title = "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [#{'by-' * count}GRR Martin] English EPUB"
      res = SearchResult.new(title: title, seeders: 25)
      total_bytes = 0
      tp = TracePoint.new(:call) do |t|
        if t.defined_class == ReleaseScorer && t.method_id == :each_continuation_subpart
          total_bytes += t.binding.local_variable_get(:raw_field).bytesize
        end
      end
      score = tp.enable { ReleaseScorer.score(res, got_req) }
      assert_equal false, score.breakdown[:auto_select_allowed]
      [ count, total_bytes ]
    end
    assert_operator bytes_by_n[1024], :<=, bytes_by_n[128] * 10
    deep_chain_res = SearchResult.new(title: "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [#{'by-' * 4096}GRR Martin] English EPUB", seeders: 25)
    assert_equal false, ReleaseScorer.score(deep_chain_res, got_req).breakdown[:auto_select_allowed]

    [
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail; by [GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail (by GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail, by GRR Martin English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - #{'[' * 9}by GRR Martin#{']' * 9} English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail by GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail by George Raymond Richard Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail by: GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail.by GRR Martin] English EPUB",
      "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail.by.GRR.Martin] English EPUB"
    ].each do |bad_got|
      res = SearchResult.new(title: bad_got, seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(res, got_req), bad_got
      assert_equal false, ReleaseScorer.score(res, got_req).breakdown[:auto_select_allowed], bad_got
    end
    ok_nested_meta = SearchResult.new(title: "George Raymond Richard Martin - A Game of Thrones [Illustrated by John Howe] - [retail (2024)] English EPUB", seeders: 25)
    assert_equal false, ReleaseScorer.extra_title_words?(ok_nested_meta, got_req)
    assert_equal true, ReleaseScorer.score(ok_nested_meta, got_req).breakdown[:auto_select_allowed]

    mort4_ebook = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort4_ebook_req = Request.create!(book: mort4_ebook, user: @user, status: :pending, language: "en")
    mort4_audio = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :audiobook)
    mort4_audio_req = Request.create!(book: mort4_audio, user: @user, status: :pending, language: "en")
    mort4_comic = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :comicbook)
    mort4_comic_req = Request.create!(book: mort4_comic, user: @user, status: :pending, language: "en")
    lf2_ebook = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    lf2_ebook_req = Request.create!(book: lf2_ebook, user: @user, status: :pending, language: "en")
    sg0_ebook = Book.create!(title: "Small Gods", author: "Terry Pratchett", book_type: :ebook)
    sg0_ebook_req = Request.create!(book: sg0_ebook, user: @user, status: :pending, language: "en")

    [
      [ mort4_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldIVRemasteredMP32024-xpost.zip", true ],
      [ mort4_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBBCIVUnabrKF82024-xpost.zip", true ],
      [ mort4_comic_req, "Terry Pratchett - Mort English CBZ-DiscworldBBC2024MP3Retail-xpost.zip", true ],
      [ mort4_ebook_req, "Terry Pratchett - Mort English EPUB-Discworld4RemasteredMP32024-xpost.zip", true ],
      [ mort4_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldIVRemasteredCB72024-xpost.zip", true ],
      [ mort4_audio_req, "Terry Pratchett - Mort English M4B-DiscworldIVUnabrEPUBRetail-xpost.zip", true ],
      [ mort4_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldIVRemasteredEPUB2024-xpost.zip", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVERSOBOOKS02", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVOYAGERBOOKS02", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVERSOBOOKS2024", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVersoBooks2024EPUB", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVoyagerBooks2024EPUB", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVERSOBOOKS03", true ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVIKINGPRESS2024", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVIKINGPRESS2010", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVIKINGPRESS02", false ],
      [ lf2_ebook_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVIKINGPRESS04", true ],
      [ sg0_ebook_req, "Terry Pratchett - Small Gods English EPUB-DiscworldVIKINGPRESS2024", false ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end

    [
      [ "Jack O'Connell, Stephen Briggs", "J. O'Connell" ],
      [ "Brian O\u2019Neill, Stephen Briggs", "B. O\u2019Neill" ],
      [ "Liam D'Arcy, Stephen Briggs", "L. D'Arcy" ],
      [ "John Smith-Jones, Stephen Briggs", "J. Smith-Jones" ],
      [ "Ana Maria L\u00F3pez-Garc\u00EDa, Stephen Briggs", "A. M. L\u00F3pez-Garc\u00EDa" ]
    ].each do |narr, abbr|
      b = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: narr, book_type: :audiobook)
      r = Request.create!(book: b, user: @user, status: :pending, language: "en")
      bad_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic (Narrator: #{abbr} brings Mort) English M4B-NODE-xpost.zip", seeders: 25)
      ok_res = SearchResult.new(title: "Terry Pratchett - The Colour of Magic (Narrator: #{abbr}) English M4B-NODE-xpost.zip", seeders: 25)
      assert_equal true, ReleaseScorer.extra_title_words?(bad_res, r), abbr
      assert_equal false, ReleaseScorer.score(bad_res, r).breakdown[:auto_select_allowed], abbr
      assert_equal false, ReleaseScorer.extra_title_words?(ok_res, r), abbr
      assert_equal true, ReleaseScorer.score(ok_res, r).breakdown[:auto_select_allowed], abbr
    end

    magic_nonarr = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    magic_nonarr_req = Request.create!(book: magic_nonarr, user: @user, status: :pending, language: "en")
    wok_audio = Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook)
    wok_audio_req = Request.create!(book: wok_audio, user: @user, status: :pending, language: "en")
    [
      [ magic_nonarr_req, "Terry Pratchett - The Colour of Magic (Narrator: Cher sang Mort) English M4B-NODE-xpost.zip", true ],
      [ magic_nonarr_req, "Terry Pratchett - The Colour of Magic (Narrator: Sting sang Mort) English M4B-NODE-xpost.zip", true ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by David Sung-Won Cho) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Mary Sung-Jin Kim) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by James Sang-Min Lee) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Lee Sang Min) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by Sung Kang) English M4B", false ],
      [ wok_audio_req, "Brandon Sanderson - The Way of Kings (Read by David Sung) English M4B", false ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end
  end

  test "rejects incompatible formats before series numbers, glued hyphenated narrator prefixes, and title-cased or hyphenated narrator work clauses" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    mort_ebook = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort_ebook_req = Request.create!(book: mort_ebook, user: @user, status: :pending, language: "en")
    mort_audio = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :audiobook)
    mort_audio_req = Request.create!(book: mort_audio, user: @user, status: :pending, language: "en")
    mort_comic = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :comicbook)
    mort_comic_req = Request.create!(book: mort_comic, user: @user, status: :pending, language: "en")

    [
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldRemasteredMP304-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-Discworld2024RemasteredMP304-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-Discworld2ndRemasteredMP304-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-RemasteredMP3Discworld04-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCFLAC04-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBbcFlac04-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCFLACRetail04-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCFLACIV-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBCAACIV-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-Discworld2024BBCFLAC04-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldBBC2024RemasteredMP304-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldRemasteredMP3-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldRemasteredCB704-xpost.epub", true ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldRemasteredEPUB04-xpost.epub", false ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldNannyOgg04-xpost.epub", false ],
      [ mort_ebook_req, "Terry Pratchett - Mort English EPUB-DiscworldMagnumOpus04-xpost.epub", false ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-DiscworldRemasteredEPUB04-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-Discworld2024RemasteredEPUB04-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-Discworld2ndRemasteredEPUB04-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-RemasteredEPUBDiscworld04-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBBCEPUB04-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBbcEpub04-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBBCEPUBIV-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBBCPDFIV-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-Discworld2024BBCEPUB04-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-DiscworldBBC2024RemasteredEPUB04-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-DiscworldRemasteredKF804-xpost.m4b", true ],
      [ mort_audio_req, "Terry Pratchett - Mort English M4B-DiscworldRemasteredMP304-xpost.m4b", false ],
      [ mort_comic_req, "Terry Pratchett - Mort English CBZ-DiscworldRemasteredEPUB04-xpost.cbz", true ],
      [ mort_comic_req, "Terry Pratchett - Mort English CBZ-DiscworldRemasteredMP304-xpost.cbz", true ],
      [ mort_comic_req, "Terry Pratchett - Mort English CBZ-DiscworldRemasteredCBZ04-xpost.cbz", false ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end

    smith_book = Book.create!(title: "Mort", author: "Terry Pratchett", narrator: "Jane Smith-Jones", book_type: :audiobook)
    smith_req = Request.create!(book: smith_book, user: @user, status: :pending, language: "en")
    lopez_book = Book.create!(title: "Mort", author: "Terry Pratchett", narrator: "Ana Maria López-García", book_type: :audiobook)
    lopez_req = Request.create!(book: lopez_book, user: @user, status: :pending, language: "en")

    [
      [ smith_req, "Terry Pratchett - Mort (Read by J. Smith-Jones) English M4B", false ],
      [ smith_req, "Terry Pratchett - Mort (Read by J.Smith-Jones) English M4B", false ],
      [ smith_req, "Terry Pratchett - Mort (Read by J.Smith-Jones Small Gods) English M4B", true ],
      [ smith_req, "Terry Pratchett - Mort (Read by J. Smith-Jones-Small-Gods) English M4B", true ],
      [ smith_req, "Terry Pratchett - Mort (Read by J. Smith-Jones.Small.Gods) English M4B", true ],
      [ smith_req, "Terry Pratchett - Mort (Read by J.Smith-Jones-Small-Gods) English M4B", true ],
      [ lopez_req, "Terry Pratchett - Mort (Read by A. M. López-García) English M4B", false ],
      [ lopez_req, "Terry Pratchett - Mort (Read by A.M. López-García) English M4B", false ],
      [ lopez_req, "Terry Pratchett - Mort (Read by A. M. López-García-Small-Gods) English M4B", true ],
      [ lopez_req, "Terry Pratchett - Mort (Read by A.M.López-García.Small.Gods) English M4B", true ],
      [ lopez_req, "Terry Pratchett - Mort (Read by A.M. López-García Small Gods) English M4B", true ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end

    [
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Nigel Planer Sang Small Gods) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Nigel Planer Sang Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Cher Sang Small Gods) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Cher Stars Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Cher Hosts Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Cher Acts Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Cher Edits Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Cher Records Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Cher Brings Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Nigel Planer Brings Small Gods) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Nigel Planer-Sang-Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Planer-Sang-Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Nigel Planer-Stars-Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Planer-Hosts-Wyrd) English M4B", true ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Lee Sang Min) English M4B", false ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by Lee Sang-Min) English M4B", false ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by David Sung-Won Cho) English M4B", false ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by John Records) English M4B", false ],
      [ mort_audio_req, "Terry Pratchett - Mort (Read by John Stars) English M4B", false ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end
  end

  test "handles multibyte UTF-8 continuation splits, chained dotted or hyphenated bylines, romanized Korean narrator names, and CamelCase Books plus year publisher tags" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    got_book = Book.create!(title: "A Game of Thrones", author: "George Raymond Richard Martin", book_type: :ebook)
    got_req = Request.create!(book: got_book, user: @user, status: :pending, language: "en")
    wok_audio = Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook)
    wok_req = Request.create!(book: wok_audio, user: @user, status: :pending, language: "en")
    mort_plain = Book.create!(title: "Mort", author: "Terry Pratchett", book_type: :ebook)
    mort_plain_req = Request.create!(book: mort_plain, user: @user, status: :pending, language: "en")
    mort4 = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    mort4_req = Request.create!(book: mort4, user: @user, status: :pending, language: "en")
    lf2 = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    lf2_req = Request.create!(book: lf2, user: @user, status: :pending, language: "en")

    [
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [Españolñ-by GRR Martin] English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [Español-by GRR Martin] English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [Español-by George Raymond Richard Martin] English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - (Español-by GRR Martin) English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail, Español-by GRR Martin] English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail.EPUB.by.GRR.Martin] English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail.retail.by.GRR.Martin] English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail.by.retail.by.GRR.Martin] English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail.by.2024.by.GRR.Martin] English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail by-GRR Martin] English EPUB", true ],
      [ got_req, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail by- GRR Martin] English EPUB", true ],
      [ wok_req, "Brandon Sanderson - The Way of Kings (Read by Lee Sang-hyun) English M4B", false ],
      [ wok_req, "Brandon Sanderson - The Way of Kings (Read by Park Sung-hoon) English M4B", false ],
      [ wok_req, "Brandon Sanderson - The Way of Kings (Read by Kim Sung-soo) English M4B", false ],
      [ wok_req, "Brandon Sanderson - The Way of Kings (Read by LEE SANG-MIN) English M4B", false ],
      [ wok_req, "brandon sanderson - the way of kings (read by lee sang min) english m4b", false ],
      [ wok_req, "brandon sanderson - the way of kings (read by lee sang-min) english m4b", false ],
      [ wok_req, "Brandon Sanderson - The Way of Kings (Read by David Sung-hoon Cho) English M4B", false ],
      [ mort_plain_req, "Terry Pratchett - Mort English EPUB-PenguinBooks2024", false ],
      [ mort4_req, "Terry Pratchett - Mort English EPUB-PenguinBooks2024", false ],
      [ mort_plain_req, "Terry Pratchett - Mort English EPUB-VersoBooks2024", false ],
      [ mort_plain_req, "Terry Pratchett - Mort English EPUB-TorBooks2024", false ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVersoBooks2024", false ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldHarperBooks2024", false ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVoyagerBooks2024", false ],
      [ lf2_req, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVersoBooks03", true ],
      [ mort_plain_req, "Terry Pratchett - Mort English EPUB-PenguinBooks02", true ],
      [ mort4_req, "Terry Pratchett - Mort English EPUB-DiscworldOpusPress2024", false ],
      [ mort4_req, "Terry Pratchett - Mort English EPUB-DiscworldOPUSPress2024", true ],
      [ mort4_req, "Terry Pratchett - Mort English EPUB-Discworldxtobook#{'sixenbook' * 15}x", true ],
      [ mort_plain_req, "Terry Pratchett - Mort English EPUB-s0#{'e0' * 10}", true ],
      [ mort_plain_req, "Terry Pratchett - Mort English EPUB-s0#{'e0' * 10}x", false ]
    ].each do |req_item, title, expected_extra|
      res = SearchResult.new(title: title, seeders: 25)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal !expected_extra, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end
  end

  test "handles MAM VIP tags and bracketed ebook LIT formats" do
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    audio_book = Book.create!(title: "The Example Book", author: "Jane Doe", book_type: :audiobook)
    audio_request = Request.create!(book: audio_book, user: @user, status: :pending, language: "en")
    ebook_book = Book.create!(title: "The Example Book", author: "Jane Doe", book_type: :ebook)
    ebook_request = Request.create!(book: ebook_book, user: @user, status: :pending, language: "en")

    [
      [ audio_request, "The Example Book by Jane Doe [ENG / M4B] [VIP]" ],
      [ audio_request, "The Example Book by Jane Doe [VIP] [ENG / M4B]" ],
      [ audio_request, "The Example Book by Jane Doe [ENG / M4B] [VIP].zip" ],
      [ audio_request, "The Example Book by Jane Doe [ENG / M4B] [VIP] - 64 kbps" ],
      [ audio_request, "The Example Book by Jane Doe [ENG / M4B] [VIP] Unabridged" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / LIT / EPUB]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB LIT / LIT]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB LIT MOBI PDF]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB LIT MOBI PDF] [VIP]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB] [VIP]" ],
      [ ebook_request, "The Example Book by Jane Doe (EPUB, LIT, MOBI)" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB LIT MOBI PDF].zip" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB / LIT / MOBI]" ],
      [ ebook_request, "The Example Book by Jane Doe [EPUB / LIT]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB / .LIT / MOBI]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB / Lit / MOBI]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB .LIT MOBI PDF]" ]
    ].each do |req_item, title|
      res = SearchResult.new(title: title, seeders: 50)
      assert_equal false, ReleaseScorer.extra_title_words?(res, req_item), title
      score = ReleaseScorer.score(res, req_item)
      assert_operator score.total, :>=, 87, "#{title} #{score.breakdown.inspect}"
      assert_equal 100, score.breakdown[:title], title
      assert_equal 100, score.breakdown[:author], title
      assert_equal 100, score.breakdown[:format], title
      assert_equal true, score.breakdown[:auto_select_allowed], title
    end

    [
      [ audio_request, "The Example Book Study Guide by Jane Doe [ENG / M4B] [VIP]" ],
      [ audio_request, "The Example Book VIP by Jane Doe [ENG / M4B]" ],
      [ audio_request, "The Example Book (VIP) by Jane Doe [ENG / M4B]" ],
      [ audio_request, "The Example Book [VIP Edition] by Jane Doe [ENG / M4B]" ],
      [ audio_request, "The Example Book by Jane Doe [ENG / EPUB LIT MOBI PDF]" ],
      [ audio_request, "The Example Book by Jane Doe [ENG / M4B LIT]" ],
      [ audio_request, "The Example Book (Abridged) by Jane Doe [ENG / M4B] [VIP]" ],
      [ ebook_request, "The Example Book Study Guide by Jane Doe [ENG / EPUB LIT MOBI PDF]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB LIT Study Guide]" ],
      [ ebook_request, "The Example Book Lit by Jane Doe [ENG / EPUB]" ],
      [ ebook_request, "The Example Book [English Lit] by Jane Doe [ENG / EPUB]" ],
      [ ebook_request, "The Example Book (Lit) by Jane Doe [ENG / EPUB]" ],
      [ ebook_request, "The Example Book by Jane Doe [Lit Ebook]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / LIT]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB LitRPG]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB LIT)" ],
      [ ebook_request, "The Example Book [English Lit / EPUB] by Jane Doe" ],
      [ ebook_request, "The Example Book [ENG Lit / EPUB] by Jane Doe" ],
      [ ebook_request, "The Example Book [English Lit, EPUB] by Jane Doe" ],
      [ ebook_request, "The Example Book [Lit / EPUB] by Jane Doe" ],
      [ ebook_request, "The Example Book by Jane Doe (EPUB, LIT, MOBI]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB LIT 2]" ],
      [ audio_request, "The Example Book [VIP] Edition by Jane Doe [ENG / M4B]" ],
      [ audio_request, "The Example Book [VIP]: Edition by Jane Doe [ENG / M4B]" ],
      [ audio_request, "The Example Book [VIP] Novel by Jane Doe [ENG / M4B]" ],
      [ ebook_request, "The Example Book [LIT / EPUB] by Jane Doe [ENG / EPUB]" ],
      [ ebook_request, "The Example Book [ / Lit / EPUB] by Jane Doe [ENG / EPUB]" ],
      [ ebook_request, "The Example Book by Jane Doe [ENG / EPUB / English Lit]" ]
    ].each do |req_item, title|
      res = SearchResult.new(title: title, seeders: 50)
      assert_equal true, ReleaseScorer.extra_title_words?(res, req_item), title
      assert_equal false, ReleaseScorer.score(res, req_item).breakdown[:auto_select_allowed], title
    end

    [ "VIP", "The VIP" ].each do |series|
      vip_audio = Book.create!(
        title: "The Example Book",
        author: "Jane Doe",
        book_type: :audiobook,
        series: series,
        series_position: "1"
      )
      vip_request = Request.create!(book: vip_audio, user: @user, status: :pending, language: "en")
      [
        [ "The Example Book by Jane Doe [VIP] 2 [ENG / M4B]", true ],
        [ "The Example Book by Jane Doe [VIP] 1 [ENG / M4B]", false ],
        [ "The Example Book by Jane Doe [ENG / M4B] [VIP]", false ],
        [ "The Example Book by Jane Doe [VIP] [2] [ENG / M4B]", true ]
      ].each do |release_title, expected_extra|
        result = SearchResult.new(title: release_title, seeders: 50)
        score = ReleaseScorer.score(result, vip_request)
        assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, vip_request), "#{series} #{release_title}"
        assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{series} #{release_title} #{score.breakdown.inspect}"
      end
    end

    lit_ebook = Book.create!(
      title: "The Example Book",
      author: "Jane Doe",
      book_type: :ebook,
      series: "Lit",
      series_position: "1"
    )
    lit_request = Request.create!(book: lit_ebook, user: @user, status: :pending, language: "en")
    [
      [ "The Example Book by Jane Doe [Lit 2 / EPUB]", true ],
      [ "The Example Book by Jane Doe [EPUB / LIT] 2", true ],
      [ "The Example Book by Jane Doe [ENG / EPUB LIT] 2", true ],
      [ "The Example Book by Jane Doe [ENG / EPUB LIT MOBI PDF]", false ]
    ].each do |release_title, expected_extra|
      result = SearchResult.new(title: release_title, seeders: 50)
      score = ReleaseScorer.score(result, lit_request)
      assert_equal expected_extra, ReleaseScorer.extra_title_words?(result, lit_request), release_title
      assert_equal !expected_extra, score.breakdown[:auto_select_allowed], "#{release_title} #{score.breakdown.inspect}"
    end
  end

  test "preserves MAM VIP and ebook LIT stripping invariants across seeded inputs" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])

    ebook_book = Book.create!(title: "The Example Book", author: "Jane Doe", book_type: :ebook)
    ebook_request = Request.create!(book: ebook_book, user: @user, status: :pending, language: "en")
    audio_book = Book.create!(title: "The Example Book", author: "Jane Doe", book_type: :audiobook)
    audio_request = Request.create!(book: audio_book, user: @user, status: :pending, language: "en")
    comic_book = Book.create!(title: "The Example Book", author: "Jane Doe", book_type: :comicbook)
    comic_request = Request.create!(book: comic_book, user: @user, status: :pending, language: "en")
    vip_series_book = Book.create!(
      title: "The Example Book",
      author: "Jane Doe",
      book_type: :audiobook,
      series: "VIP",
      series_position: "1"
    )
    vip_series_request = Request.create!(book: vip_series_book, user: @user, status: :pending, language: "en")

    ebook_scorer = ReleaseScorer.new(SearchResult.new(title: "The Example Book by Jane Doe", request: ebook_request), ebook_request)
    audio_scorer = ReleaseScorer.new(SearchResult.new(title: "The Example Book by Jane Doe", request: audio_request), audio_request)
    comic_scorer = ReleaseScorer.new(SearchResult.new(title: "The Example Book by Jane Doe", request: comic_request), comic_request)

    random = Random.new(812)
    format_tokens = %w[EPUB PDF MOBI AZW AZW3 FB2 ENG English]
    separators = [ " / ", " | ", " ", ", " ]
    bracket_pairs = [ [ "[", "]" ], [ "(", ")" ], [ "[", ")" ] ]
    derivatives = [ "Study Guide", "Workbook", "Summary", "Commentary" ]
    sequels = %w[2 3 4]
    format_variants = [
      "[VIP] [ENG / EPUB]",
      "[ENG / EPUB] [VIP]",
      "[ENG / EPUB LIT MOBI PDF]",
      "[EPUB / LIT]"
    ]

    120.times do
      bracket_tokens = Array.new(random.rand(1..4)) { format_tokens.sample(random: random) }
      random.rand(1..3).times do
        bracket_tokens.insert(random.rand(0..bracket_tokens.length), random.rand(2).zero? ? "LIT" : ".LIT")
      end
      inner = bracket_tokens.each_with_index.flat_map do |token, idx|
        idx.zero? ? [ token ] : [ separators.sample(random: random), token ]
      end.join
      open, close = bracket_pairs.sample(random: random)
      format_title = "The Example Book by Jane Doe #{open}#{inner}#{close} [VIP]"

      lit_once = ebook_scorer.send(:strip_bracketed_ebook_lit_format, format_title)
      lit_twice = ebook_scorer.send(:strip_bracketed_ebook_lit_format, lit_once)
      assert_equal lit_once, lit_twice, format_title

      vip_once = ebook_scorer.send(:strip_bracketed_vip_tags, format_title)
      vip_twice = ebook_scorer.send(:strip_bracketed_vip_tags, vip_once)
      assert_equal vip_once, vip_twice, format_title

      [ audio_scorer, comic_scorer ].each do |scorer|
        assert_equal format_title, scorer.send(:strip_bracketed_ebook_lit_format, format_title), format_title
      end

      derivative = derivatives.sample(random: random)
      sequel = sequels.sample(random: random)
      format_variant = format_variants.sample(random: random)
      derivative_title = "The Example Book #{derivative} #{sequel} by Jane Doe #{format_variant}"
      derivative_result = SearchResult.new(title: derivative_title, seeders: 50)
      derivative_scorer = ReleaseScorer.new(derivative_result, ebook_request)
      assert_equal true, derivative_scorer.send(:extra_title_words?), derivative_title
      assert_equal false, derivative_scorer.score.breakdown[:auto_select_allowed], derivative_title

      position = random.rand(2..9)
      series_title = "The Example Book by Jane Doe [VIP] #{position} [ENG / M4B]"
      series_result = SearchResult.new(title: series_title, seeders: 50)
      series_scorer = ReleaseScorer.new(series_result, vip_series_request)
      assert_equal true, series_scorer.send(:extra_title_words?), series_title
      assert_equal false, series_scorer.score.breakdown[:auto_select_allowed], series_title
    end

    (2..9).each do |position|
      series_title = "The Example Book by Jane Doe [VIP] #{position} [ENG / M4B]"
      series_result = SearchResult.new(title: series_title, seeders: 50)
      series_scorer = ReleaseScorer.new(series_result, vip_series_request)
      assert_equal true, series_scorer.send(:extra_title_words?), series_title
      assert_equal false, series_scorer.score.breakdown[:auto_select_allowed], series_title
    end

    repeated_vip_title = "The Example Book by Jane Doe #{'[VIP] ' * 100}[ENG / M4B]"
    repeated_vip_once = ebook_scorer.send(:strip_bracketed_vip_tags, repeated_vip_title)
    repeated_vip_twice = ebook_scorer.send(:strip_bracketed_vip_tags, repeated_vip_once)
    assert_equal repeated_vip_once, repeated_vip_twice, repeated_vip_title
  end

  def wind_score(size_bytes:)
    ReleaseScorer.score(
      SearchResult.new(
        title: "The Name of the Wind - Patrick Rothfuss - English Audiobook M4B",
        seeders: 50,
        size_bytes: size_bytes
      ),
      @request
    )
  end
end
