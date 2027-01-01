# frozen_string_literal: true

require "test_helper"

class AutoSelectServiceTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @book = books(:ebook_pending)
    @user = users(:one)
    @request = Request.create!(
      book: @book,
      user: @user,
      status: :searching,
      language: "en"
    )

    Setting.find_or_create_by(key: "auto_select_confidence_threshold").update!(
      value: "50",
      value_type: "integer",
      category: "auto_select"
    )

    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
  end

  test "auto-selects an exact ebook whose author is named Dan" do
    @book.update!(title: "Hyperion", author: "Dan Simmons")
    result = create_search_result(
      title: "Dan Simmons - Hyperion (epub)",
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:danhyperion",
      confidence_score: nil,
      detected_language: nil
    )
    result.calculate_score!

    assert_nil result.detected_language
    assert_equal 50, result.score_breakdown["language"]

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal result, selection.search_result
    end
  end

  test "does not auto-select a release tagged Danish in brackets for an English request" do
    @book.update!(title: "Hyperion", author: "Dan Simmons")
    result = create_search_result(
      title: "Dan Simmons - Hyperion [Dan] (epub)",
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:danhyperiontagged",
      confidence_score: nil,
      detected_language: nil
    )
    result.calculate_score!

    assert_equal "da", result.detected_language
    assert_equal 0, result.score_breakdown["language"]

    assert_no_enqueued_jobs(only: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert_not selection.success?
      assert_equal :no_matching_results, selection.reason
    end
  end

  test "selects best downloadable result meeting seeder threshold" do
    result = create_search_result(seeders: 10, magnet_url: "magnet:?test")

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?
      assert_equal :auto_selected, selection.reason
      assert_equal result, selection.search_result
    end

    assert result.reload.selected?
    assert @request.reload.downloading?
    assert_equal 1, @request.downloads.count
  end

  test "skips when no downloadable results" do
    create_search_result(seeders: 10)

    selection = AutoSelectService.call(@request)

    refute selection.success?
    assert_equal :no_downloadable_results, selection.reason
    assert @request.reload.searching?
    assert_equal 0, @request.downloads.count
  end

  test "skips when best result below seeder threshold" do
    Setting.find_or_create_by(key: "auto_select_min_seeders").update!(
      value: "5",
      value_type: "integer",
      category: "auto_select"
    )

    result = create_search_result(seeders: 2, magnet_url: "magnet:?test")

    selection = AutoSelectService.call(@request)

    refute selection.success?
    assert_equal :below_seeder_threshold, selection.reason
    assert_equal result, selection.search_result
    assert result.reload.pending?
    assert @request.reload.searching?
  end

  test "usenet results bypass seeder check" do
    Setting.find_or_create_by(key: "auto_select_min_seeders").update!(
      value: "100",
      value_type: "integer",
      category: "auto_select"
    )

    result = create_search_result(
      seeders: nil,
      download_url: "http://example.com/download.nzb"
    )

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?
      assert_equal :auto_selected, selection.reason
    end

    assert result.reload.selected?
  end

  test "direct download results bypass seeder check" do
    Setting.find_or_create_by(key: "auto_select_min_seeders").update!(
      value: "100",
      value_type: "integer",
      category: "auto_select"
    )

    result = create_search_result(
      seeders: nil,
      source: SearchResult::SOURCE_ZLIBRARY,
      download_url: nil,
      magnet_url: nil
    )

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?
      assert_equal :auto_selected, selection.reason
    end

    assert result.reload.selected?
  end

  test "custom provider direct results bypass seeder check" do
    Setting.find_or_create_by(key: "auto_select_min_seeders").update!(
      value: "100",
      value_type: "integer",
      category: "auto_select"
    )
    provider = AcquisitionProvider.create!(
      name: "Custom Provider",
      url: "http://provider.test"
    )

    result = create_search_result(
      seeders: nil,
      source: SearchResult::SOURCE_CUSTOM,
      acquisition_provider: provider,
      provider_result_id: "custom-direct",
      provider_payload: { "download_type" => "direct" },
      download_url: nil,
      magnet_url: nil
    )

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?
      assert_equal :auto_selected, selection.reason
    end

    assert result.reload.selected?
  end

  test "creates download record and enqueues job on success" do
    result = create_search_result(
      title: "Test Book - Audiobook",
      seeders: 10,
      size_bytes: 500_000_000,
      magnet_url: "magnet:?test"
    )

    assert_difference "@request.downloads.count", 1 do
      assert_enqueued_with(job: DownloadJob) do
        AutoSelectService.call(@request)
      end
    end

    download = @request.downloads.last
    assert_equal "Test Book - Audiobook", download.name
    assert_equal 500_000_000, download.size_bytes
    assert download.queued?
  end

  test "selects best result first based on ordering" do
    low_seeder = create_search_result(seeders: 5, magnet_url: "magnet:?low")
    high_seeder = create_search_result(seeders: 100, magnet_url: "magnet:?high")

    selection = AutoSelectService.call(@request)

    assert selection.success?
    assert_equal high_seeder, selection.search_result
  end

  test "does not auto-select a later result that repeats a blocklisted info hash" do
    shared_hash = "a" * 40
    other_hash = "b" * 40
    blocked = create_search_result(
      seeders: 100,
      status: :rejected,
      magnet_url: nil,
      download_url: "http://indexer.example/old.torrent",
      info_hash: shared_hash
    )
    blocked.blocklist!("Download not found in client")
    duplicate = create_search_result(
      seeders: 80,
      magnet_url: nil,
      download_url: "http://other.example/same.torrent",
      info_hash: shared_hash
    )
    fallback = create_search_result(seeders: 5, magnet_url: "magnet:?xt=urn:btih:#{other_hash}")

    selection = AutoSelectService.call(@request)

    assert selection.success?
    assert_equal fallback, selection.search_result
    assert duplicate.reload.rejected?
    assert_not duplicate.blocklisted?
  end

  test "does not auto-select a hash after refresh search removes the blocklisted result" do
    shared_hash = "a" * 40
    other_hash = "b" * 40
    blocked = create_search_result(
      seeders: 40,
      status: :selected,
      magnet_url: "magnet:?xt=urn:btih:#{shared_hash}"
    )
    download = @request.downloads.create!(
      name: blocked.title,
      search_result: blocked,
      status: :failed,
      external_id: shared_hash,
      download_type: "torrent"
    )
    SettingsService.set(:auto_select_enabled, false)
    @request.handle_download_failure!(download, reason: "Download not found in client")
    SettingsService.set(:auto_select_enabled, true)
    @request.update!(status: :not_found)
    @request.refresh_search!

    assert_nil download.reload.search_result_id
    assert_not @request.search_results.exists?(guid: blocked.guid)

    duplicate = create_search_result(seeders: 90, magnet_url: "magnet:?xt=urn:btih:#{shared_hash}")
    fallback = create_search_result(seeders: 4, magnet_url: "magnet:?xt=urn:btih:#{other_hash}")

    selection = AutoSelectService.call(@request)

    assert selection.success?
    assert_equal fallback, selection.search_result
    assert_not duplicate.reload.selected?
  end

  test "an advertised info hash does not clear a release GUID that failed as another torrent" do
    failed_hash = "b" * 40
    advertised_hash = "a" * 40
    other_hash = "c" * 40
    @request.downloads.create!(
      name: "Failed release",
      status: :failed,
      external_id: failed_hash,
      download_type: "torrent",
      blocklisted_info_hash: failed_hash,
      blocklisted_release_guid: "opaque-guid"
    )
    same_release = create_search_result(
      guid: "opaque-guid",
      seeders: 90,
      magnet_url: nil,
      download_url: "https://indexer.example/download?id=1",
      info_hash: advertised_hash
    )
    fallback = create_search_result(seeders: 4, magnet_url: "magnet:?xt=urn:btih:#{other_hash}")

    selection = AutoSelectService.call(@request)

    assert selection.success?
    assert_equal fallback, selection.search_result
    assert_not same_release.reload.selected?
  end

  test "skips a new GUID when an ambiguous magnet contains a failed torrent" do
    failed_hash = "b" * 40
    other_hash = "a" * 40
    @request.downloads.create!(
      name: "Failed release",
      status: :failed,
      external_id: failed_hash,
      download_type: "torrent",
      blocklisted_info_hash: failed_hash,
      blocklisted_release_guid: "failed-guid"
    )
    duplicate = create_search_result(
      guid: "another-indexer-guid",
      seeders: 90,
      magnet_url: "magnet:?xt=urn:btih:#{failed_hash}&dn=Book#xt=urn:btih:#{other_hash}"
    )
    fallback = create_search_result(seeders: 4, magnet_url: "magnet:?xt=urn:btih:#{other_hash}")

    selection = AutoSelectService.call(@request)

    assert selection.success?
    assert_equal fallback, selection.search_result
    assert_not duplicate.reload.selected?
  end

  test "a magnet exact topic for another torrent lets a previously failed GUID auto-select" do
    failed_hash = "b" * 40
    @request.downloads.create!(
      name: "Failed release",
      status: :failed,
      external_id: failed_hash,
      download_type: "torrent",
      blocklisted_info_hash: failed_hash,
      blocklisted_release_guid: "opaque-guid"
    )
    replacement = create_search_result(guid: "opaque-guid", seeders: 90, magnet_url: "magnet:?xt=urn:btih:#{"a" * 40}")
    create_search_result(seeders: 4, magnet_url: "magnet:?xt=urn:btih:#{"c" * 40}")

    selection = AutoSelectService.call(@request)

    assert selection.success?
    assert_equal replacement, selection.search_result
  end

  test "still auto-selects a torrent whose download was cancelled rather than blocklisted" do
    shared_hash = "e" * 40
    cancelled = create_search_result(seeders: 15, magnet_url: "magnet:?xt=urn:btih:#{shared_hash}")
    @request.downloads.create!(
      name: cancelled.title,
      search_result: cancelled,
      status: :failed,
      external_id: shared_hash,
      download_type: "torrent"
    )

    selection = AutoSelectService.call(@request)

    assert selection.success?
    assert_equal cancelled, selection.search_result
  end

  test "skips blocklisted best candidate and selects next eligible result" do
    blocklisted = create_search_result(seeders: 100, magnet_url: "magnet:?blocked")
    blocklisted.blocklist!("Previous failure")
    fallback = create_search_result(seeders: 10, magnet_url: "magnet:?fallback")

    selection = AutoSelectService.call(@request)

    assert selection.success?
    assert_equal fallback, selection.search_result
    assert blocklisted.reload.blocklisted?
    assert fallback.reload.selected?
  end

  test "returns no matching results when all matching candidates are blocklisted" do
    blocklisted = create_search_result(seeders: 100, magnet_url: "magnet:?blocked")
    blocklisted.blocklist!("Previous failure")

    selection = AutoSelectService.call(@request)

    refute selection.success?
    assert_equal :no_matching_results, selection.reason
    assert_equal 0, @request.downloads.count
  end

  test "rejects other results when selecting" do
    selected = create_search_result(seeders: 100, magnet_url: "magnet:?best")
    other1 = create_search_result(seeders: 50, magnet_url: "magnet:?other1")
    other2 = create_search_result(seeders: 25, magnet_url: "magnet:?other2")

    perform_enqueued_jobs do
      AutoSelectService.call(@request)
    end

    assert selected.reload.selected?
    assert other1.reload.rejected?
    assert other2.reload.rejected?
  end

  test "skips blocked formats and selects next allowed result" do
    SettingsService.set(:ebook_rejected_formats, [ "mobi" ])

    blocked = create_search_result(
      title: "Test Result English EPUB MOBI",
      seeders: 100,
      magnet_url: "magnet:?blocked",
      confidence_score: 99
    )
    allowed = create_search_result(
      title: "Test Result English EPUB",
      seeders: 10,
      magnet_url: "magnet:?allowed",
      confidence_score: 95
    )

    selection = AutoSelectService.call(@request)

    assert selection.success?
    assert_equal allowed, selection.search_result
    assert blocked.reload.rejected?
  end

  test "does not auto-select a confidently conflicting comic issue" do
    @book.update!(
      title: "Saga",
      author: "Brian K. Vaughan",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-437",
      issue_number: "7",
      series: "Saga",
      series_position: "7"
    )
    result = create_search_result(
      title: "Saga #8 English Comic CBZ",
      seeders: 100,
      magnet_url: "magnet:?conflicting-issue"
    )
    result.calculate_score!

    selection = AutoSelectService.call(@request)

    assert_not selection.success?
    assert_equal :no_matching_results, selection.reason
    assert result.reload.pending?
    assert_equal 0, @request.downloads.count
  end

  test "does not auto-select a comic issue from a conflicting release year" do
    @book.update!(
      title: "Batman - #1 - The Legend of the Batman",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-105811",
      issue_number: "1",
      series: "Batman",
      series_position: "1",
      release_date: Date.new(2018, 4, 1),
      series_start_year: 1940
    )
    result = create_search_result(
      title: "Batman #001 (2016) English Comic CBZ",
      seeders: 100,
      magnet_url: "magnet:?conflicting-run"
    )
    result.calculate_score!

    selection = AutoSelectService.call(@request)

    assert_not selection.success?
    assert_equal :no_matching_results, selection.reason
    assert result.reload.pending?
    assert_equal 0, @request.downloads.count
  end

  test "does not auto-select a multi-issue comic pack" do
    @book.update!(
      title: "Saga - #1",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-438",
      issue_number: "1",
      series: "Saga",
      series_position: "1"
    )
    result = create_search_result(
      title: "Saga #001-#006 English Comic CBZ",
      seeders: 100,
      magnet_url: "magnet:?issue-pack"
    )
    result.calculate_score!

    selection = AutoSelectService.call(@request)

    assert_not selection.success?
    assert_equal :no_matching_results, selection.reason
    assert result.reload.pending?
    assert_equal 0, @request.downloads.count
  end

  test "does not auto-select an exact comic issue with a conflicting format" do
    @book.update!(
      title: "Saga - #7",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-439",
      issue_number: "7",
      series: "Saga",
      series_position: "7"
    )
    result = create_search_result(
      title: "Saga #007 English EPUB",
      seeders: 100,
      magnet_url: "magnet:?conflicting-format"
    )
    result.calculate_score!

    selection = AutoSelectService.call(@request)

    assert_not selection.success?
    assert_equal :no_matching_results, selection.reason
    assert_equal :exact, result.score_breakdown["issue_match"].to_sym
    assert_equal 0, result.score_breakdown["format"]
    assert_not result.score_breakdown["auto_select_allowed"]
    assert result.reload.pending?
    assert_equal 0, @request.downloads.count
  end

  test "does not auto-select when the requested series is only a release title suffix" do
    assert_comic_title_not_auto_selected(
      series: "X",
      issue: "7",
      title: "Generation X #007 English Comic CBZ"
    )
  end

  test "does not auto-select a whitespace-separated comic issue pack" do
    assert_comic_title_not_auto_selected(
      series: "Saga",
      issue: "1",
      title: "Saga #001 002 English Comic CBZ"
    )
  end

  test "does not auto-select a partially consumed comic issue label" do
    assert_comic_title_not_auto_selected(
      series: "Saga",
      issue: "1",
      title: "Saga #1-A English Comic CBZ"
    )
  end

  test "does not auto-select a punctuation-extended series identity" do
    assert_comic_title_not_auto_selected(
      series: "X",
      issue: "23",
      title: "X-23 English Comic CBZ"
    )
  end

  test "does not auto-select an issue pack with a language word separator" do
    assert_comic_title_not_auto_selected(
      series: "Saga",
      issue: "1",
      title: "Saga #1 y 2 English Comic CBZ"
    )
  end

  test "does not auto-select a marked year-shaped issue pack" do
    assert_comic_title_not_auto_selected(
      series: "2000 AD",
      issue: "2000",
      title: "2000.AD #2000 and #2012 English Comic CBZ"
    )
  end

  test "does not auto-select an issue marker consumed as series punctuation" do
    assert_comic_title_not_auto_selected(
      series: "X-23",
      issue: "7",
      title: "X #23 #007 English Comic CBZ"
    )
  end

  test "does not auto-select a conflicting unwrapped release year" do
    assert_comic_title_not_auto_selected(
      series: "Batman",
      issue: "1",
      release_date: Date.new(2018, 4, 1),
      series_start_year: 1940,
      title: "2016 Batman #001 English Comic CBZ"
    )
  end

  test "auto-selects a 100-confidence release whose title contains FRENCH" do
    assert_french_release_auto_selected("The Pending Ebook.Another.Author.2026.FRENCH.ePUB.")
  end

  test "auto-selects a 100-confidence release whose title contains TRUEFRENCH" do
    assert_french_release_auto_selected("The Pending Ebook.Another.Author.2024.TRUEFRENCH.EPUB")
  end

  test "scores from 40 to 80 auto-select only when the admin threshold allows them" do
    SettingsService.set(:auto_select_confidence_threshold, 90)
    low = create_search_result(confidence_score: 40, seeders: 10, magnet_url: "magnet:?low-score")
    mid = create_search_result(confidence_score: 80, seeders: 10, magnet_url: "magnet:?mid-score")

    selection = AutoSelectService.call(@request)

    assert_not selection.success?
    assert_equal :no_matching_results, selection.reason
    assert low.reload.pending?
    assert mid.reload.pending?

    SettingsService.set(:auto_select_confidence_threshold, 80)

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?
      assert_equal mid, selection.search_result
    end

    assert mid.reload.selected?
    assert_not low.reload.selected?
  end

  test "file size limits block auto-select only for releases outside the range" do
    SettingsService.set(:auto_select_confidence_threshold, 40)
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "20 MB")

    outside = sized_ebook_result(size_bytes: 80.megabytes, magnet_url: "magnet:?outside-size")
    outside.calculate_score!
    assert_equal "above_max", outside.score_breakdown["file_size_status"]
    assert_equal ReleaseScorer::FILE_SIZE_OUT_OF_RANGE_PENALTY, outside.file_size_adjustment
    assert_not outside.auto_select_allowed_by_preferences?

    selection = AutoSelectService.call(@request)

    assert_not selection.success?
    assert_equal :no_matching_results, selection.reason
    assert outside.reload.pending?

    inside = sized_ebook_result(size_bytes: 5.megabytes, magnet_url: "magnet:?inside-size")
    inside.calculate_score!
    assert_equal "within", inside.score_breakdown["file_size_status"]
    assert_equal 0, inside.file_size_adjustment
    assert inside.auto_select_allowed_by_preferences?

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal inside, selection.search_result
    end

    assert inside.reload.selected?
    assert outside.reload.rejected?
  end

  test "a release with no reported size still auto-selects when size limits are set" do
    SettingsService.set(:auto_select_confidence_threshold, 40)
    SettingsService.set(:ebook_min_file_size, "1 MB")
    SettingsService.set(:ebook_max_file_size, "20 MB")
    result = sized_ebook_result(size_bytes: nil, magnet_url: nil, download_url: "http://example.com/unknown-size.nzb", seeders: nil)
    result.calculate_score!

    assert_equal "unknown", result.score_breakdown["file_size_status"]
    assert_equal 0, result.file_size_adjustment
    assert result.auto_select_allowed_by_preferences?

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal result, selection.search_result
    end
  end

  test "automatic selection reapplies a file size limit saved after search" do
    SettingsService.set(:auto_select_confidence_threshold, 40)
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "")

    oversized = sized_ebook_result(size_bytes: 80.megabytes, magnet_url: "magnet:?oversized-cached", seeders: 50)
    oversized.calculate_score!
    cached_score = oversized.confidence_score
    oversized.update!(
      confidence_score: cached_score - 8,
      score_breakdown: oversized.score_breakdown.merge(
        "search_attempt" => "author_title",
        "search_query" => "The Pending Ebook",
        "search_penalty" => 8
      )
    )
    assert oversized.auto_select_allowed_by_preferences?
    assert_operator oversized.confidence_score, :>, 45

    inside = sized_ebook_result(size_bytes: 5.megabytes, magnet_url: "magnet:?inside-cached", seeders: 10)
    inside.calculate_score!
    inside.update!(confidence_score: 45)

    SettingsService.set(:ebook_max_file_size, "20 MB")

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal inside, selection.search_result
    end

    oversized.reload
    assert_not oversized.auto_select_allowed_by_preferences?
    assert_equal "above_max", oversized.score_breakdown["file_size_status"]
    assert_equal ReleaseScorer::FILE_SIZE_OUT_OF_RANGE_PENALTY, oversized.file_size_adjustment
    assert_equal 8, oversized.score_breakdown["search_penalty"]
    assert_equal "author_title", oversized.score_breakdown["search_attempt"]
    assert_equal cached_score + ReleaseScorer::FILE_SIZE_OUT_OF_RANGE_PENALTY - 8, oversized.confidence_score
    assert oversized.rejected?
    assert inside.reload.selected?
  end

  test "automatic selection clears a stale file size penalty when the limit is removed" do
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "20 MB")

    result = sized_ebook_result(size_bytes: 80.megabytes, magnet_url: "magnet:?cleared-size-limit")
    result.calculate_score!
    penalized_score = result.confidence_score
    result.update!(
      confidence_score: penalized_score - 8,
      score_breakdown: result.score_breakdown.merge(
        "search_attempt" => "author_title",
        "search_penalty" => 8
      )
    )
    assert_not result.auto_select_allowed_by_preferences?
    assert_operator result.confidence_score, :<, 90

    SettingsService.set(:ebook_max_file_size, "")

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal result, selection.search_result
    end

    result.reload
    assert_nil result.file_size_limit_status
    assert_equal 0, result.file_size_adjustment
    assert result.auto_select_allowed_by_preferences?
    assert_equal 8, result.score_breakdown["search_penalty"]
    assert_equal penalized_score - ReleaseScorer::FILE_SIZE_OUT_OF_RANGE_PENALTY - 8, result.confidence_score
  end

  test "blank file size settings leave a small release selectable" do
    SettingsService.set(:auto_select_confidence_threshold, 40)
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "")
    result = sized_ebook_result(size_bytes: 100, magnet_url: "magnet:?tiny-ebook")
    result.calculate_score!

    assert_nil result.file_size_limit_status
    assert_equal 0, result.file_size_adjustment
    assert result.auto_select_allowed_by_preferences?

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal result, selection.search_result
    end
  end

  test "does not auto-select a derivative that extends the requested title" do
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [ "epub" ])
    @book.update!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :ebook)

    releases = [
      [ "Jane Austen - Pride and Prejudice (epub)", 1_200_000 ],
      [ "Jane.Austen.Pride.and.Prejudice.2000.RETAiL.EPUB.eBook-NODE", 2_000_000 ],
      [ "Seth Grahame-Smith - [Pride and Prejudice and Zombies 01] - Pride and Prejudice and Zombies and Jane Austen (retail) (epub)", 900_000 ],
      [ "Jane.Austen.&.Pamela.Jane.&.Deborah.Guyol-Pride.and.Prejudice.and.Kitties.(epub)", 850_000 ],
      [ "Jane Austens Pride and Prejudice Sequel Bundle (Linda Berdoll - Mr Darcy Takes a Wife) (epub)", 3_000_000 ],
      [ "Jane.Austen.-.The.Annotated.Pride.and.Prejudice.-.David.M.Shapard.(epub)", 1_500_000 ],
      [ "Jane.Austen.-.Pride.and.Prejudice.-.Laura.Wood.(retail).(epub)", 1_100_000 ],
      [ "Rose Fairbanks - [Jane Austen Reimaginings 09] - The Secrets of Pemberley - A Pride and Prejudice Variation (epub)", 338.kilobytes ],
      [ "Summary of Pride and Prejudice (epub)", 400_000 ],
      [ "Workbook for Pride and Prejudice - Jane Austen (epub)", 750_000 ]
    ]
    results = releases.map do |title, size_bytes|
      result = create_search_result(
        title: title,
        size_bytes: size_bytes,
        seeders: nil,
        magnet_url: nil,
        download_url: "http://example.com/#{SecureRandom.hex(4)}.nzb",
        confidence_score: nil,
        detected_language: nil
      )
      result.calculate_score!
      result
    end
    novel = results[0]
    scene = results[1]
    fanfic = results[7]
    derivatives = results.drop(2)

    assert_equal 100, novel.confidence_score, novel.score_breakdown.inspect
    assert_equal 100, fanfic.confidence_score, fanfic.score_breakdown.inspect
    assert_operator fanfic.size_bytes, :<, novel.size_bytes

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal novel, selection.search_result
    end

    assert novel.reload.selected?
    assert_not scene.reload.selected?
    assert_equal true, scene.score_breakdown["auto_select_allowed"]
    derivatives.each do |result|
      assert @request.search_results.exists?(id: result.id), result.title
      assert_not result.reload.selected?, result.title
      assert_equal false, result.score_breakdown["auto_select_allowed"], result.title
    end
  end

  test "rejects pre-upgrade persisted derivative search results at auto-select time" do
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    @book.update!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :ebook)

    stale_derivative = create_search_result(
      title: "Rose Fairbanks - [Jane Austen Reimaginings 09] - The Secrets of Pemberley - A Pride and Prejudice Variation (epub)",
      size_bytes: 338.kilobytes,
      seeders: 20,
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "auto_select_allowed" => true }
    )

    selection = AutoSelectService.call(@request)

    assert_not selection.success?
    assert_equal :no_matching_results, selection.reason
    assert_not stale_derivative.reload.selected?
  end

  test "selection result error reason works" do
    result = AutoSelectService::SelectionResult.new(selected: false, reason: :error)

    refute result.success?
    assert_equal :error, result.reason
    assert_nil result.search_result
  end

  test "selects exact title over smaller possessive spin-off release" do
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [ "epub" ])
    book = Book.create!(title: "The Lighthouse", author: "Jane Example", book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :pending, language: "en")
    spinoff = request.search_results.create!(
      guid: "lighthouse-spinoff",
      title: "Jane Example - The Lighthouse's Wedding (epub)",
      download_url: "http://indexer.example/lighthouse-spinoff.nzb",
      magnet_url: nil,
      size_bytes: 130.kilobytes,
      seeders: nil,
      confidence_score: nil,
      detected_language: nil
    )
    secret = request.search_results.create!(
      guid: "lighthouse-secret",
      title: "Jane Example - The Lighthouse's Secret (epub)",
      download_url: "http://indexer.example/lighthouse-secret.nzb",
      magnet_url: nil,
      size_bytes: 150.kilobytes,
      seeders: nil,
      confidence_score: nil,
      detected_language: nil
    )
    exact = request.search_results.create!(
      guid: "lighthouse-exact",
      title: "Jane Example - The Lighthouse (epub)",
      download_url: "http://indexer.example/lighthouse-exact.nzb",
      magnet_url: nil,
      size_bytes: 500.kilobytes,
      seeders: nil,
      confidence_score: nil,
      detected_language: nil
    )

    [ spinoff, secret, exact ].each(&:calculate_score!)

    assert_operator spinoff.score_breakdown["title"], :<, 100
    assert_operator secret.score_breakdown["title"], :<, 100
    assert_equal 100, exact.score_breakdown["title"]
    assert_operator spinoff.confidence_score, :<, exact.confidence_score

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(request)

      assert selection.success?, selection.reason.to_s
      assert_equal exact, selection.search_result
    end

    assert exact.reload.selected?
    assert_not spinoff.reload.selected?
    assert_not secret.reload.selected?
  end

  test "vetoes sole possessive spin-off candidates including pre-upgrade persisted scores" do
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [ "epub" ])

    SettingsService.set(:auto_select_confidence_threshold, 90)
    persisted_book = Book.create!(title: "The Lighthouse", author: "Jane Example", book_type: :ebook)
    persisted_request = Request.create!(book: persisted_book, user: @user, status: :pending, language: "en")
    persisted_request.search_results.create!(
      guid: "persisted-lighthouse-spinoff",
      title: "Jane Example - The Lighthouse's Wedding (epub)",
      download_url: "http://indexer.example/persisted-lighthouse-spinoff.nzb",
      size_bytes: 130.kilobytes,
      confidence_score: 100,
      score_breakdown: { "title" => 100, "auto_select_allowed" => true },
      detected_language: "en"
    )
    assert_no_enqueued_jobs(only: DownloadJob) do
      selection = AutoSelectService.call(persisted_request)
      assert_not selection.success?
      assert_equal :no_matching_results, selection.reason
    end

    SettingsService.set(:auto_select_confidence_threshold, 85)
    fresh_request = Request.create!(book: persisted_book, user: @user, status: :pending, language: "en")
    fresh_spinoff = fresh_request.search_results.create!(
      guid: "fresh-lighthouse-spinoff",
      title: "Jane Example - The Lighthouse's Wedding [English] (epub)",
      download_url: "http://indexer.example/fresh-lighthouse-spinoff.nzb",
      size_bytes: 130.kilobytes
    )
    fresh_spinoff.calculate_score!
    assert_operator fresh_spinoff.confidence_score, :>=, 85
    assert_not fresh_spinoff.score_breakdown["auto_select_allowed"]
    assert_no_enqueued_jobs(only: DownloadJob) do
      selection = AutoSelectService.call(fresh_request)
      assert_not selection.success?
      assert_equal :no_matching_results, selection.reason
    end

    SettingsService.set(:auto_select_confidence_threshold, 90)
    long_book = Book.create!(title: "The Great Lighthouse on the Rocky Coast", author: "Jane Example", book_type: :ebook)
    long_request = Request.create!(book: long_book, user: @user, status: :pending, language: "en")
    long_spinoff = long_request.search_results.create!(
      guid: "long-lighthouse-spinoff",
      title: "Jane Example - The Great Lighthouse on the Rocky Coast's Wedding [English] (epub)",
      download_url: "http://indexer.example/long-lighthouse-spinoff.nzb",
      size_bytes: 130.kilobytes
    )
    long_spinoff.calculate_score!
    assert_operator long_spinoff.confidence_score, :>=, 90
    assert_not long_spinoff.score_breakdown["auto_select_allowed"]
    assert_no_enqueued_jobs(only: DownloadJob) do
      selection = AutoSelectService.call(long_request)
      assert_not selection.success?
      assert_equal :no_matching_results, selection.reason
    end

    fullwidth_book = Book.create!(title: "The Lighthouse", author: "Susan Wedding", book_type: :ebook)
    fullwidth_request = Request.create!(book: fullwidth_book, user: @user, status: :pending, language: "en")
    fullwidth_spinoff = fullwidth_request.search_results.create!(
      guid: "fullwidth-lighthouse-spinoff",
      title: "The Lighthouse\uFF07s Wedding [English] (epub)",
      download_url: "http://indexer.example/fullwidth-lighthouse-spinoff.nzb",
      size_bytes: 130.kilobytes
    )
    fullwidth_spinoff.calculate_score!
    assert_operator fullwidth_spinoff.score_breakdown["title"], :<, 100
    assert_not fullwidth_spinoff.score_breakdown["auto_select_allowed"]
    assert_no_enqueued_jobs(only: DownloadJob) do
      selection = AutoSelectService.call(fullwidth_request)
      assert_not selection.success?
      assert_equal :no_matching_results, selection.reason
    end

    initial_author_book = Book.create!(title: "The Lighthouse", author: "S Wedding", book_type: :ebook)
    [ "'", "\uFF07" ].each_with_index do |apostrophe, index|
      SettingsService.set(:auto_select_confidence_threshold, 85)
      initial_request = Request.create!(book: initial_author_book, user: @user, status: :pending, language: "en")
      initial_spinoff = initial_request.search_results.create!(
        guid: "initial-author-spinoff-#{index}",
        title: "The Lighthouse#{apostrophe}s Wedding [English] (epub)",
        download_url: "http://indexer.example/initial-author-spinoff-#{index}.nzb",
        size_bytes: 130.kilobytes
      )
      initial_spinoff.calculate_score!
      assert_operator initial_spinoff.score_breakdown["title"], :<, 100
      assert_not initial_spinoff.score_breakdown["auto_select_allowed"]
      assert_no_enqueued_jobs(only: DownloadJob) do
        selection = AutoSelectService.call(initial_request)
        assert_not selection.success?
        assert_equal :no_matching_results, selection.reason
      end

      SettingsService.set(:auto_select_confidence_threshold, 90)
      persisted_initial = Request.create!(book: initial_author_book, user: @user, status: :pending, language: "en")
      persisted_initial.search_results.create!(
        guid: "persisted-initial-author-spinoff-#{index}",
        title: "The Lighthouse#{apostrophe}s Wedding [English] (epub)",
        download_url: "http://indexer.example/persisted-initial-author-spinoff-#{index}.nzb",
        size_bytes: 130.kilobytes,
        confidence_score: 100,
        score_breakdown: { "title" => 100, "auto_select_allowed" => true },
        detected_language: "en"
      )
      assert_no_enqueued_jobs(only: DownloadJob) do
        selection = AutoSelectService.call(persisted_initial)
        assert_not selection.success?
        assert_equal :no_matching_results, selection.reason
      end
    end
  end

  private

  def assert_french_release_auto_selected(title)
    @request.update!(language: "fr")
    result = create_search_result(
      title: title,
      seeders: nil,
      download_url: "http://example.com/#{SecureRandom.hex(8)}.nzb",
      magnet_url: nil,
      confidence_score: nil,
      detected_language: nil
    )
    result.calculate_score!

    assert_equal 100, result.score_breakdown["language"], title
    assert_equal 100, result.confidence_score, title
    assert_equal "fr", result.detected_language, title

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal result, selection.search_result
    end
  end

  def assert_comic_title_not_auto_selected(
    series:,
    issue:,
    title:,
    release_date: nil,
    series_start_year: nil
  )
    @book.update!(
      title: "#{series} - ##{issue}",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-#{SecureRandom.random_number(1_000_000_000)}",
      issue_number: issue,
      series: series,
      series_position: issue,
      release_date: release_date,
      series_start_year: series_start_year
    )
    result = create_search_result(
      title: title,
      seeders: 100,
      magnet_url: "magnet:?#{SecureRandom.hex(20)}"
    )
    result.calculate_score!

    selection = AutoSelectService.call(@request)

    assert_not selection.success?
    assert_equal :no_matching_results, selection.reason
    assert result.reload.pending?
    assert_equal 0, @request.downloads.count
  end

  test "skips higher-seeded derivative and selects legitimate edition with release metadata" do
    @book.update!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook, series: "The Lord of the Rings", narrator: nil)
    selected_chapters = create_search_result(
      title: "J R R Tolkien - The Hobbit [Selected Chapters 01] English EPUB",
      seeders: 200,
      magnet_url: "magnet:?xt=urn:btih:hobbitderivative",
      confidence_score: nil,
      detected_language: nil
    )
    single_chapter = create_search_result(
      title: "J R R Tolkien - The Hobbit [Chapter 01] English EPUB",
      seeders: 250,
      magnet_url: "magnet:?xt=urn:btih:hobbitchapter01",
      confidence_score: nil,
      detected_language: nil
    )
    second_volume = create_search_result(
      title: "J R R Tolkien - The Hobbit English EPUB-xpost.epub [Volume 2]",
      seeders: 300,
      magnet_url: "magnet:?xt=urn:btih:hobbitvol2",
      confidence_score: nil,
      detected_language: nil
    )
    legitimate = create_search_result(
      title: "J R R Tolkien - [Lord of the Rings 00] - The Hobbit (75th Anniversary Edition) English EPUB",
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:hobbitlegit",
      confidence_score: nil,
      detected_language: nil
    )
    selected_chapters.calculate_score!
    single_chapter.calculate_score!
    second_volume.calculate_score!
    legitimate.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal legitimate, selection.search_result
    end
  end

  test "skips contradictory alternate-spelling series tags and standalone discrete file lists while allowing bracketed codec bitrates" do
    @book.update!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook, series: nil, series_position: nil, narrator: nil)
    contradictory = create_search_result(
      title: "J. R. R. Tolkien - The Hobbit English EPUB-xpost.epub [Middle-Earth 01] [MiddleEarth 02]",
      seeders: 200,
      magnet_url: "magnet:?xt=urn:btih:hobbitcontradictory",
      confidence_score: nil,
      detected_language: nil
    )
    compact_article_contradictory = create_search_result(
      title: "J. R. R. Tolkien - The Hobbit [The Middle Earth 01] English EPUB-NODE-xpost.epub [TheMiddleEarth 02]",
      seeders: 250,
      magnet_url: "magnet:?xt=urn:btih:hobbitcompactarticle",
      confidence_score: nil,
      detected_language: nil
    )
    legitimate_ebook = create_search_result(
      title: "J. R. R. Tolkien - The Hobbit (75th Anniversary Edition) English EPUB",
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:hobbitebookok",
      confidence_score: nil,
      detected_language: nil
    )
    contradictory.calculate_score!
    compact_article_contradictory.calculate_score!
    legitimate_ebook.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(@request)

      assert selection.success?, selection.reason.to_s
      assert_equal legitimate_ebook, selection.search_result
    end

    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    audio_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, series: "Middle Earth", series_position: "1")
    audio_request = Request.create!(book: audio_book, user: @user, status: :searching, language: "en")
    discrete_list = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit [Middle Earth] [01, 03 files] English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 200,
      magnet_url: "magnet:?xt=urn:btih:hobbitdiscretelist",
      confidence_score: nil,
      detected_language: nil
    )
    padded_discrete_list = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit [Middle Earth] [#{" " * 17}01,#{" " * 24}03 files] English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 250,
      magnet_url: "magnet:?xt=urn:btih:hobbitpaddedlist",
      confidence_score: nil,
      detected_language: nil
    )
    dot_padded_list = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit [Middle Earth] [.01,.03.files] English M4B-xpost.m4b",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 260,
      magnet_url: "magnet:?xt=urn:btih:hobbitdotpaddedlist",
      confidence_score: nil,
      detected_language: nil
    )
    comma_hyphen_range = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [01], - [03 files]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 270,
      magnet_url: "magnet:?xt=urn:btih:hobbitcommahyphenrange",
      confidence_score: nil,
      detected_language: nil
    )
    bracketed_bitrate = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b, [Middle Earth 01] [03 files]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:hobbitbitrate64",
      confidence_score: nil,
      detected_language: nil
    )
    discrete_list.calculate_score!
    padded_discrete_list.calculate_score!
    dot_padded_list.calculate_score!
    comma_hyphen_range.calculate_score!
    bracketed_bitrate.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(audio_request)

      assert selection.success?, selection.reason.to_s
      assert_equal bracketed_bitrate, selection.search_result
    end

    pos2_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, series: "Middle Earth", series_position: "2")
    pos2_request = Request.create!(book: pos2_book, user: @user, status: :searching, language: "en")
    one_file_list = pos2_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b [Middle Earth] [02, 1 file]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 250,
      magnet_url: "magnet:?xt=urn:btih:hobbitonefilelist",
      confidence_score: nil,
      detected_language: nil
    )
    one_file_range = pos2_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b [Middle Earth] [02] – [1 file]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 260,
      magnet_url: "magnet:?xt=urn:btih:hobbitonefilerange",
      confidence_score: nil,
      detected_language: nil
    )
    one_file_ratio = pos2_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b [Middle Earth] [02/1 file]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 270,
      magnet_url: "magnet:?xt=urn:btih:hobbitonefileratio",
      confidence_score: nil,
      detected_language: nil
    )
    roman_one_wrong = pos2_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth I]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 280,
      magnet_url: "magnet:?xt=urn:btih:hobbitromanone",
      confidence_score: nil,
      detected_language: nil
    )
    spaced_comma_dash = pos2_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth] [02, - 1 file]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 290,
      magnet_url: "magnet:?xt=urn:btih:hobbitspacedcommadash",
      confidence_score: nil,
      detected_language: nil
    )
    valid_one_file = pos2_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [1/1 – file] English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:hobbitvalidonefile",
      confidence_score: nil,
      detected_language: nil
    )
    one_file_list.calculate_score!
    one_file_range.calculate_score!
    one_file_ratio.calculate_score!
    roman_one_wrong.calculate_score!
    spaced_comma_dash.calculate_score!
    valid_one_file.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(pos2_request)

      assert selection.success?, selection.reason.to_s
      assert_equal valid_one_file, selection.search_result
    end

    roman_one_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, series: "Middle Earth", series_position: "I")
    roman_one_request = Request.create!(book: roman_one_book, user: @user, status: :searching, language: "en")
    wrong_roman_two = roman_one_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth II]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 250,
      magnet_url: "magnet:?xt=urn:btih:hobbitwrongromantwo",
      confidence_score: nil,
      detected_language: nil
    )
    valid_roman_one = roman_one_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth I]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:hobbitvalidromanone",
      confidence_score: nil,
      detected_language: nil
    )
    wrong_roman_two.calculate_score!
    valid_roman_one.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(roman_one_request)

      assert selection.success?, selection.reason.to_s
      assert_equal valid_roman_one, selection.search_result
    end

    comma_dec_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, series: "Middle Earth", series_position: "1,5")
    comma_dec_request = Request.create!(book: comma_dec_book, user: @user, status: :searching, language: "en")
    wrong_pos_one = comma_dec_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 250,
      magnet_url: "magnet:?xt=urn:btih:hobbitwrongposone",
      confidence_score: nil,
      detected_language: nil
    )
    wrong_neg_one_half = comma_dec_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth \u22121.5]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 260,
      magnet_url: "magnet:?xt=urn:btih:hobbitwrongnegonehalf",
      confidence_score: nil,
      detected_language: nil
    )
    valid_one_half = comma_dec_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 1.5] [2024-08-03]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:hobbitvalidonehalf",
      confidence_score: nil,
      detected_language: nil
    )
    wrong_pos_one.calculate_score!
    wrong_neg_one_half.calculate_score!
    valid_one_half.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(comma_dec_request)

      assert selection.success?, selection.reason.to_s
      assert_equal valid_one_half, selection.search_result
    end

    roman_16_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, series: "Middle Earth", series_position: "XVI")
    roman_16_request = Request.create!(book: roman_16_book, user: @user, status: :searching, language: "en")
    wrong_pos_17 = roman_16_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 17]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 250,
      magnet_url: "magnet:?xt=urn:btih:hobbitwrongpos17",
      confidence_score: nil,
      detected_language: nil
    )
    valid_roman_16 = roman_16_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book XVI]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:hobbitvalidroman16",
      confidence_score: nil,
      detected_language: nil
    )
    wrong_pos_17.calculate_score!
    valid_roman_16.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(roman_16_request)

      assert selection.success?, selection.reason.to_s
      assert_equal valid_roman_16, selection.search_result
    end

    dresden_book = Book.create!(title: "Storm Front", author: "Jim Butcher", book_type: :audiobook, series: "The Dresden Files", series_position: "01")
    dresden_request = Request.create!(book: dresden_book, user: @user, status: :searching, language: "en")
    wrong_book_neg = dresden_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Jim Butcher - Storm Front English M4B-NODE-xpost.m4b [The Dresden Files Book -1]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 250,
      magnet_url: "magnet:?xt=urn:btih:dresdenwrongneg",
      confidence_score: nil,
      detected_language: nil
    )
    valid_dresden_dated = dresden_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Jim Butcher - Storm Front [The Dresden Files] [2024-08-03] English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:dresdenvaliddated",
      confidence_score: nil,
      detected_language: nil
    )
    wrong_book_neg.calculate_score!
    valid_dresden_dated.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(dresden_request)

      assert selection.success?, selection.reason.to_s
      assert_equal valid_dresden_dated, selection.search_result
    end

    hobbit_pos_one_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, series: "Middle Earth", series_position: "1")
    hobbit_pos_one_request = Request.create!(book: hobbit_pos_one_book, user: @user, status: :searching, language: "en")
    wrong_candidates = [
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book.#-1]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth T #-1]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book 01,00]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 08,64kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 08,25 min]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 8,25 min]"
    ].each_with_index.map do |title, idx|
      sr = hobbit_pos_one_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 250 - idx,
        magnet_url: "magnet:?xt=urn:btih:hobbitwrongp2#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
      sr
    end
    valid_hobbit_one = hobbit_pos_one_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 01,64kbps]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:hobbitvalid0164",
      confidence_score: nil,
      detected_language: nil
    )
    valid_hobbit_one.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(hobbit_pos_one_request)

      assert selection.success?, selection.reason.to_s
      assert_equal valid_hobbit_one, selection.search_result
    end
    wrong_candidates.each do |candidate|
      assert_not candidate.reload.selected?, candidate.title
      assert_equal false, candidate.score_breakdown["auto_select_allowed"], candidate.title
    end

    hobbit_105_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, series: "Middle Earth", series_position: "1.05")
    hobbit_105_request = Request.create!(book: hobbit_105_book, user: @user, status: :searching, language: "en")
    unicode_wrong_candidates = [
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book 01,05]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book ٠١,٠٥]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book ০১,০৫]",
      "J. R. R. Tolkien - The Hobbit [Disc] [٠٢,٢٥ min] English M4B"
    ].each_with_index.map do |title, idx|
      sr = hobbit_105_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 250 - idx,
        magnet_url: "magnet:?xt=urn:btih:hobbitunicode105#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
      sr
    end
    valid_hobbit_105 = hobbit_105_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth Book 1,05]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:hobbitvalid105",
      confidence_score: nil,
      detected_language: nil
    )
    valid_hobbit_105.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(hobbit_105_request)

      assert selection.success?, selection.reason.to_s
      assert_equal valid_hobbit_105, selection.search_result
    end
    unicode_wrong_candidates.each do |candidate|
      assert_not candidate.reload.selected?, candidate.title
      assert_equal false, candidate.score_breakdown["auto_select_allowed"], candidate.title
    end

    contradictory_titles = [
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1 of 2]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1 of 2]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1/2]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1/2024]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]/2024/2",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2/4 files]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] / [25 tracks]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [14 tracks] [25 tracks]",
      "J. R. R. Tolkien - The Hobbit English M4B [2] / [Track]",
      "J. R. R. Tolkien - The Hobbit English M4B [02] - Track",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [12:34:56] / [2]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2024-08] / [2]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [03/08/2024] / [2]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [1 disc] [2 discs]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [1 CD] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 Tracks - 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - 2024 - 99]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - 2024 - 01:05 - 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks English 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [1.14 tracks]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [English] [2 CDs] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [128 kbps] [2 CDs] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [English 2024] [2 CDs] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [1 CD] English [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [File 1/1] / [14 files] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Track 1/1] / [14 tracks] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [14 files] / [File 1/1] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - English - II]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks / [02]]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] / [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [14]",
      "J. R. R. Tolkien - The Hobbit English MP3 [MP3 CD] [2]",
      "J. R. R. Tolkien - The Hobbit English MP3 [MP3 CDs] [2]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [MP3 CD] [2] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2 Retail] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [File 1/1] [14 files]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [File 1/1] [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [2 CDs Retail] [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs Retail] [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs Retail 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2024-01-07 Retail] [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1]/2024",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [Retail 2024] + [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [Retail 2024] & [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / Retail 2024 + 02",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs VBR 128 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [14 tracks WEB-DL 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file WEB-DL 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] + [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [02].zip",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [MP3] [128] [02]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [File 1/1] / [2 CDs VBR 128] [64 VBR] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs VBR 128] + [64 VBR]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [128 VBR] [64 VBR] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] of 2",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file + 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file & 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file Retail + 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file + 02].zip",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [02 Retail]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [1 file Retail 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 1 file 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 CD Retail 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 file Retail 02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 2 CDs 01]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [1]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [1/1] [14 files]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] / [1/1] [14 files]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [1 of 1] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1/1] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] [Disc 1/1]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [2024 CD] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Single File] [1000 files] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [12:34:56] / [2] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1 [of 2]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] of 2",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] of [2]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [of: 2]"
    ]

    [
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1 of 1]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]",
      "J. R. R. Tolkien - The Hobbit [Disc 1/1] / English / M4B",
      "J. R. R. Tolkien - The Hobbit English [Disc 1/1] / [64 M4B]",
      "J. R. R. Tolkien - The Hobbit English [Disc 1/1] / [128 MP3]",
      "J. R. R. Tolkien - The Hobbit English [Disc 1/1]/[256kbps] [M4B]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]/256kbps",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]/14 files",
      "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1/[256kbps]",
      "J. R. R. Tolkien - The Hobbit English [Disc 1/1]/[64 M4B]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [14 files]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / 14 files",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1]/14 tracks",
      "J. R. R. Tolkien - The Hobbit English M4B Disc 1/1/[14 tracks]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [19 chapters]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [12:34:56]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / 12:34:56",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [2024-08]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [03/08/2024]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] / [1 disc]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [12:34:56] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [2024-08] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 disc] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 7,5 hours]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - 2024 - 01:05]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [English] [1 CD] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [128 kbps] [1 CD] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [1 CD] [English 2024] [1 CD] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [File 1/1] / [1 file] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Track 1/1] / [1 track] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Disc 1/1] / [14 files] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks - English]",
      "J. R. R. Tolkien - The Hobbit English MP3 [Multi File] [14 files]",
      "J. R. R. Tolkien - The Hobbit English MP3 [Multi-File] [14 files]",
      "[1/1] - J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] [1 file]",
      "J. R. R. Tolkien - The Hobbit English M4B [3 CDs] [12:34:56 CD]",
      "J. R. R. Tolkien - The Hobbit English M4B [3 CDs] [2024 CD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English M4B [Disc 1/1] [2024 CD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [MP3 CD] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 \u2014[MP3 CD] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [Audio CDs] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [MP3 CDs] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [1/1] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 of 1] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] / [1/1] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 of 1] [14 files]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [1 of 1] [14 files]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [14 files]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [File 1/1]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] / [1/1 File]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] / [Disc 1/1]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 CD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 file]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file]",
      "J. R. R. Tolkien - The Hobbit English MP3 [Disc] [1 file]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [1 CD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 CD Retail]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [2 CDs Retail]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs Retail]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2024-01-07 Retail]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [Retail 2024]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [2 CDs VBR 128]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [File 1/1] / [2 CDs VBR 128] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [2024]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [MP3] [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [128] [MP3]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] [VBR] [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] of 8 hours",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] of 8 hours 30 minutes",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 file] of 128 kbps",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / [English 2024]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] / Retail 2024",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [1 track]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [14 tracks]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [1 track] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.m4b [CD] [14 tracks]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File 1/1] [2024]",
      "J. R. R. Tolkien - The Hobbit English MP3 [File] [2024 1 file]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 1 file]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2024 1 file] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 2 CDs]",
      "J. R. R. Tolkien - The Hobbit English MP3 [CD] [2024 128 kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2024 2 CDs] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2 CDs Retail] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2 CDs Retail].zip",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.m4b [CD] [2 CDs Retail]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [MP3 CDs] [2 CDs] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [MP3 CD] [2 CDs] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE [CD] [2 CDs] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B [1000 files] [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Single File] [1 file] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit Disc 1 of 1 / English M4B",
      "J. R. R. Tolkien - The Hobbit English M4B [CD] [1 of 1]",
      "J. R. R. Tolkien - The Hobbit English M4B [1 of 1 Disc]",
      "J. R. R. Tolkien - The Hobbit English M4B Disc 1 of 1",
      "J. R. R. Tolkien - The Hobbit Disc 1/1 English M4B",
      "J. R. R. Tolkien - The Hobbit English M4B CD 1 of 1",
      "J. R. R. Tolkien - The Hobbit File 1 of 1 English M4B"
    ].each_with_index do |valid_title, idx|
      complete_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
      complete_request = Request.create!(book: complete_book, user: @user, status: :searching, language: "en")
      batch_contradictory = idx.zero? ? contradictory_titles : contradictory_titles.first(2)
      contradictory_candidates = batch_contradictory.each_with_index.map do |bad_title, bad_idx|
        sr = complete_request.search_results.create!(
          guid: SecureRandom.uuid,
          title: bad_title,
          indexer: "TestIndexer",
          status: :pending,
          seeders: 250 - bad_idx,
          magnet_url: "magnet:?xt=urn:btih:hobbitpartial#{idx}#{bad_idx}",
          confidence_score: nil,
          detected_language: nil
        )
        sr.calculate_score!
        sr
      end
      complete_candidate = complete_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: valid_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:hobbitcomplete#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      complete_candidate.calculate_score!

      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(complete_request)

        assert selection.success?, "#{valid_title}: #{selection.reason}"
        assert_equal complete_candidate, selection.search_result, valid_title
      end
      contradictory_candidates.each do |candidate|
        assert_not candidate.reload.selected?, candidate.title
        assert_equal false, candidate.score_breakdown["auto_select_allowed"], candidate.title
      end
    end

    hobbit_pos_two_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, series: "Middle Earth", series_position: "2")
    hobbit_pos_two_request = Request.create!(book: hobbit_pos_two_book, user: @user, status: :searching, language: "en")
    wrong_series_or_partial = [
      "J. R. R. Tolkien - The Hobbit [Middle Earth 03] Disc 1 of 1 English M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] Disc 1 of 2 English M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] Disc 1/1 [of 2] English M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] of 2 English M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] [of: 2] English M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2024] / [2] English M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2024] / [English] / [2] M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [14 files] / [M4B] / [2]",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [14 files] / M4B / [2]",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / M4B / [2 files] / [4 files]",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [1 file] / [2 files] M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2 files] / [1 file] M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1 / 2 files / 4 files] M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / [2 files] / [4 files] M4B",
      "J. R. R. Tolkien - The Hobbit [Middle Earth 02] [Disc 1/1] / 64 kbps / [2] English M4B"
    ].each_with_index.map do |bad_title, idx|
      sr = hobbit_pos_two_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 250 - idx,
        magnet_url: "magnet:?xt=urn:btih:hobbitpos2bad#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
      sr
    end
    valid_pos_two_complete = hobbit_pos_two_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit [Middle Earth 02] Disc 1 of 1 English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:hobbitpos2valid",
      confidence_score: nil,
      detected_language: nil
    )
    valid_pos_two_complete.calculate_score!

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(hobbit_pos_two_request)

      assert selection.success?, selection.reason.to_s
      assert_equal valid_pos_two_complete, selection.search_result
    end
    wrong_series_or_partial.each do |candidate|
      assert_not candidate.reload.selected?, candidate.title
      assert_equal false, candidate.score_breakdown["auto_select_allowed"], candidate.title
    end

    [
      [ "12 Rules for Life", "Jordan Peterson", "Jordan Peterson - [Disc 1/1] - 12 Rules for Life English M4B", nil ],
      [ "11/22/63", "Stephen King", "Stephen King - [Disc 1/1] - 11/22/63 English M4B", nil ],
      [ "On Writing", "Stephen King", "Stephen King - On Writing English MP3 [Read by the Author]", nil ],
      [ "On Writing", "Stephen King", "Stephen King - On Writing English MP3 [Narrated by the Author]", nil ],
      [ "The Shining", "Stephen King", "Stephen King - The Shining English M4B-xpost.m4b [Campbell Scott]", "Campbell Scott" ]
    ].each_with_index do |(title, author, release_title, narrator), idx|
      num_book = Book.create!(title: title, author: author, narrator: narrator, book_type: :audiobook)
      num_request = Request.create!(book: num_book, user: @user, status: :searching, language: "en")
      candidate = num_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: release_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:numtitle#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      candidate.calculate_score!

      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(num_request)

        assert selection.success?, "#{release_title}: #{selection.reason}"
        assert_equal candidate, selection.search_result, release_title
      end
    end

    shining_book = Book.create!(title: "The Shining", author: "Stephen King", book_type: :audiobook)
    shining_request = Request.create!(book: shining_book, user: @user, status: :searching, language: "en")
    wrapped_slash_candidates = [
      "Stephen King - The Shining English M4B-xpost.m4b / [Doctor Sleep]",
      "Stephen King - The Shining English M4B [AABBCCDD] / [Doctor Sleep]",
      "Stephen King - The Shining English M4B [AABBCCDD] \u2044 [Doctor Sleep]",
      "Stephen King - The Shining English M4B-xpost.m4b / [Middle Earth 01]"
    ].each_with_index.map do |bad_title, idx|
      sr = shining_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100 - idx,
        magnet_url: "magnet:?xt=urn:btih:shiningwrap#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
      sr
    end
    assert_no_enqueued_jobs(only: DownloadJob) do
      selection = AutoSelectService.call(shining_request)
      assert_not selection.success?
    end
    wrapped_slash_candidates.each do |candidate|
      assert_not candidate.reload.selected?, candidate.title
      assert_equal false, candidate.score_breakdown["auto_select_allowed"], candidate.title
    end
  end

  test "enforces single bare bitrate limit and explicit media unit precedence" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    bitrate_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    bitrate_request = Request.create!(book: bitrate_book, user: @user, status: :searching, language: "en")
    conflicting_bitrate_candidates = [
      "J. R. R. Tolkien - The Hobbit English M4B [128 VBR].zip [64 VBR] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English MP3 [128 VBR] [64 VBR]",
      "J. R. R. Tolkien - The Hobbit English MP3 [128 VBR] MP3.zip [64 VBR]",
      "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR 64",
      "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR 64 VBR",
      "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR 64 files 32 VBR",
      "J. R. R. Tolkien - The Hobbit English M4B [128 VBR] MP3-NODE [64 VBR] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 128 VBR 64 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 128 VBR] [64 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [M4B] 128 [02]",
      "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [128] / [M4B] [02]",
      "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] 128 [M4B Retail 02]",
      "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Chapters 5] [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English Audiobook MP3 Chapters 5 [2025]",
      "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [128] [64 VBR]",
      "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [128] [64] [VBR]",
      "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [\u0661\u0662\u0668] [\u0666\u0664 VBR]",
      "J. R. R. Tolkien - The Hobbit English MP3 [Chapters 5] [2025 128 MP3]",
      "J. R. R. Tolkien - The Hobbit English MP3 [Audio CD] [2025 128 MP3 64 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128] [64 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128] [64]",
      "J. R. R. Tolkien - The Hobbit English M4B-StudyGuide-xpost.m4b [128]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024 02]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3 \u2212128] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 \u2212128 MP3] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3 -128] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [MP3 \u2212128]",
      "J. R. R. Tolkien - The Hobbit English M4B [MP3 \u2212128] [64 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [MP3 -128] [64 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [02]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD 2024 [02]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024) [02]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD [2024] [02]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD 2",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [-2 CDs] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [\u22122 CDs] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 -128kbps] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [MP3 -128kbps]",
      "J. R. R. Tolkien - The Hobbit English [M4B], [64]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [M4B], [64]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 + 128]",
      "J. R. R. Tolkien - The Hobbit English M4B [MP3 + 128]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024-01-02) [02]",
      "J. R. R. Tolkien - The Hobbit English M4B [-2 tracks]",
      "J. R. R. Tolkien - The Hobbit English M4B [\u22122 tracks]",
      "J. R. R. Tolkien - The Hobbit English M4B [-1 file]",
      "J. R. R. Tolkien - The Hobbit English M4B [\u22121 file]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [-2 Tracks] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [MP3\u2212128kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B [MP3 \u2212.5 hours]",
      "J. R. R. Tolkien - The Hobbit English M4B [MP3 | 128]",
      "J. R. R. Tolkien - The Hobbit English M4B [M4B] | [64]",
      "J. R. R. Tolkien - The Hobbit English [MP3 | 128].m4b",
      "J. R. R. Tolkien - The Hobbit English [M4B] | [64].m4b",
      "J. R. R. Tolkien - The Hobbit | [Peter Pan] English M4B",
      "J. R. R. Tolkien - The Hobbit English M4B-xpost.m4b | [Silmarillion 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [AABBCCDD] | [Peter Pan]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [64] [CBR] [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] [64] [CBR] [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [2 CDs] [64] [CBR] [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024], [64].m4b",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024]; [64].m4b",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 | MP3]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 | 128 kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] | [MP3]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 MP3 | 128 kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [MP3 64 | 128 kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [2024], [64]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64], [CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64]; [CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Unabridged] | [ABCDEF12] [Peter Pan]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Unabridged]#{'_' * 96}| [ABCDEF12] [Peter Pan]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64]#{'_' * 96}| [ABCDEF12] [CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] [ABCDEF12] | [DEADBEEF]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] [ABCDEF12] | [DEADBEEF],",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] [ABCDEF12] | [DEADBEEF] / [123456AB]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] / [ABCDEF12] | [DEADBEEF]",
      "J. R. R. Tolkien - The Hobbit English M4B [Unabridged] \u2192 [Peter Pan]",
      "J. R. R. Tolkien - The Hobbit English M4B [Unabridged] ~ [Peter Pan]",
      "J. R. R. Tolkien - The Hobbit English M4B [64 CBR | + English]",
      "J. R. R. Tolkien - The Hobbit English M4B [English + | CBR 64]",
      "J. R. R. Tolkien - The Hobbit English MP3 [64],\v[2024]",
      "J. R. R. Tolkien - The Hobbit English MP3 [64], [2024)",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps (retail)",
      "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS 96 kbps [Unabridged] [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERS 96 kbps [Andy Serkis] [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps / [Andy Serkis] [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [64] [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps [Andy Serkis]",
      "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED-CHAPTERS.zip",
      "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED01 [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED01-xpost.m4b",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 96-64kbps",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [96-64kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [64-64kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [64-999kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR [2024-64kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [2024-64kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR 2024-64kbps",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac VBR [1920-2048kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [2024 - 64 kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 2024 - 64 kbps",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac VBR 1920 - 2048kbps",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 1920 - 2048kbps VBR",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1920 - 2048kbps VBR [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE - 1920 - 2048kbps VBR [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost - 1920 - 2048kbps VBR [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac  - 1920 - 2048kbps VBR",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac  - 1920 - 2048kbps - VBR",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac - 1920 - 2048kbps / VBR",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1920 - 2048 kb/s - VBR [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac - 1920 - 2048kbps - VBR_FLAC",
      "J. R. R. Tolkien - The Hobbit FLAC-NODE-xpost.flac - 1920 - 2048kbps - [English] - VBR_FLAC",
      "J. R. R. Tolkien - The Hobbit FLAC-NODE-xpost.flac - 1920 - 2048kbps - English - VBR FLAC",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac VBR [1412-1600kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3 640-960kbps VBR",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A 640-960kbps VBR",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from ALAC) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from_ALAC) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from.ALAC) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A (ALAC.to.M4A) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from [ALAC]) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A (from FLAC/ALAC) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A.from.FLAC.and.ALAC 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A.from.FLAC.ALAC 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A from_FLAC_ALAC 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC] and WAV ALAC 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC/ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC/ALAC, retail] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC | ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A from (FLAC / ALAC) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC.FLAC.to.M4A 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A from [FLAC] / [ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook WAV VBR [1412-1600kbps]",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC VBR [1412-1600kbps].m4a",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1411kbps",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 63~96 kb/s [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64~96 kb/s [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR 64~96",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR 96~64kbps",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR 64~96kbps [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [64], [Middle Earth 02]",
      "J. R. R. Tolkien - The Hobbit English M4B [64], [Illustrated by Alan Lee]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64], [Andy Serkis]",
      "J. R. R. Tolkien - The Hobbit English M4B [64],#{' ' * 16}[2024]",
      "J. R. R. Tolkien - The Hobbit English M4B [64], \u2014\u2014\u2014\u2014\u2014 [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 CBR + English]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64] | [ABCDEF12] [CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [CBR] | [ABCDEF12] [64]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64], [ABCDEF12] [CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [64], [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B [64], [978-0-14-118280-3]",
      "J. R. R. Tolkien - The Hobbit English M4B [64 | MP3]"
    ].each_with_index.map do |bad_title, idx|
      sr = bitrate_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 200 - idx,
        magnet_url: "magnet:?xt=urn:btih:bitratebad#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
      sr
    end
    assert_no_enqueued_jobs(only: DownloadJob) do
      selection = AutoSelectService.call(bitrate_request)
      assert_not selection.success?
    end
    conflicting_bitrate_candidates.each do |candidate|
      assert_not candidate.reload.selected?, candidate.title
      assert_equal false, candidate.score_breakdown["auto_select_allowed"], candidate.title
    end

    [
      "J. R. R. Tolkien - The Hobbit English MP3 [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English MP3 [128 VBR] MP3.zip",
      "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] 128 VBR 64 files",
      "J. R. R. Tolkien - The Hobbit English MP3 [Disc 1/1] [M4B] 64 files [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Chapters] [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [Disc 1/1] [128 VBR] 64 chapters [2025]",
      "J. R. R. Tolkien - The Hobbit English Audiobook MP3 [128] [64 files]",
      "J. R. R. Tolkien - The Hobbit English MP3 [Audio CD] [2025 128 MP3]",
      "J. R. R. Tolkien - The Hobbit English MP3 [Disc] [2025 128 MP3]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128] [64 files]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [128]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [128] [64 files] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English-xpost.m4b [128] [64 files]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3 128] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 128 MP3] [Middle Earth 01]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3: 128]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD] [2025 MP3, 128]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD 2024",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD - 2024",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024)",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024) [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD [2024] [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024) [2 CDs].m4b",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD [2024] [128 VBR] [AABBCCDD]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024-01-02) [2 CDs]",
      "J. R. R. Tolkien - The Hobbit English M4B Audio CD (2024-01-02) [128 VBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [64 CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024], [64 CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024]; [64 CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] | [64 CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [CBR 64] | [Audio CD 2024]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 MP3]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [MP3 | 64 kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Audio CD 2024] | [64 CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Audio CD 2024] | [64 CBR].m4b",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [2024], [64 CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 CBR], [2024]",
      "J. R. R. Tolkien - The Hobbit M4B [64 CBR | English]",
      "J. R. R. Tolkien - The Hobbit English M4B [64 CBR | Unabridged]",
      "J. R. R. Tolkien - The Hobbit M4B [English | 64 CBR]",
      "J. R. R. Tolkien - The Hobbit MP3 [64], English",
      "J. R. R. Tolkien - The Hobbit MP3 [64]; English",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE 96 kbps",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Unabridged] [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Andy Serkis] [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Andy Serkis].m4b",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps [Andy Serkis].zip",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps [Andy Serkis] [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps [Andy Serkis].m4b",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96kbps [Andy Serkis].zip",
      "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED",
      "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED.zip",
      "J. R. R. Tolkien - The Hobbit English MP3-CHAPTERED.zip",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR 64~96kbps",
      "J. R. R. Tolkien - The Hobbit English MP3 64~96kbps",
      "J. R. R. Tolkien - The Hobbit English MP3 64~96kb/s",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 64~96 kb/s",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR 64~96kb/s",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 [VBR] [64~96 kb/s]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64~96 kb/s",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64~96 kbps",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64 - 96 kbps",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 64-96 kb/s",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 63~96 kb/s",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR 16~512 kbps",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR 64 ~ 96 kbps",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR [64~96 kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3 VBR [2024] [64kbps]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 VBR [2024] [64kbps]",
      "J. R. R. Tolkien - The Hobbit English - 2024 - 64 kbps MP3",
      "J. R. R. Tolkien - The Hobbit English - 2024 - 64 kbps VBR MP3",
      "J. R. R. Tolkien - The Hobbit [English] - 2024 - 64 kbps VBR MP3",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 [English] - 2024 - 64 kbps VBR",
      "J. R. R. Tolkien - The Hobbit [English] - 2024 - 64 kbps - VBR_MP3",
      "J. R. R. Tolkien - The Hobbit English FLAC 640-960kbps VBR",
      "J. R. R. Tolkien - The Hobbit English FLAC 640 - 960 kbps VBR",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 640-960kbps VBR",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac VBR 640~1100 kbps",
      "J. R. R. Tolkien - The Hobbit FLAC-NODE-xpost.flac - 640 - 960kbps - [English] - [Unabridged] - [Audiobook] - VBR_FLAC",
      "J. R. R. Tolkien - The Hobbit English Audiobook WAV 640-960kbps VBR",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC 640-960kbps VBR",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook FLAC (from M4B) 640-960kbps VBR.flac",
      "J. R. R. Tolkien - The Hobbit English Audiobook (from M4B to ALAC) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook [from M4B to ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [M4B] [ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 1411kbps",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 1411 kb/s",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1411kbps [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE 1411 kbps [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English MP3-NODE-xpost.mp3 64 - 96 kbps VBR",
      "J. R. R. Tolkien - The Hobbit English FLAC-NODE-xpost.flac 2024 - 1411kbps",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE 96 kbps (retail).zip",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE [Unabridged] 96 kbps [ABCDEF12]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [64 CBR] [ABCDEF12] | [DEADBEEF],",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [64] [CBR]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [CBR] [64]",
      "J. R. R. Tolkien - The Hobbit English M4B [2 CDs] [64] [CBR].m4b",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks] [64] [CBR]",
      "J. R. R. Tolkien - The Hobbit English [MP3 | 128 kbps].m4b",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 \u0661\u0662\u0668]",
      "J. R. R. Tolkien - The Hobbit English M4B [Audio CD 2024] [MP3 \u0967\u0968\u096e]"
    ].each_with_index do |valid_title, idx|
      ok_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", narrator: "Andy Serkis", book_type: :audiobook)
      ok_request = Request.create!(book: ok_book, user: @user, status: :searching, language: "en")
      ok_candidate = ok_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: valid_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 50,
        magnet_url: "magnet:?xt=urn:btih:bitratemp3ok#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      ok_candidate.calculate_score!

      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(ok_request)

        assert selection.success?, "#{valid_title}: #{selection.reason}"
        assert_equal ok_candidate, selection.search_result, valid_title
      end
    end

    SettingsService.set(:audiobook_preferred_formats, [ "m4b" ])
    [
      "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [M4B] 128",
      "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [128] / [M4B]",
      "J. R. R. Tolkien - The Hobbit English M4B [File 1/1] [M4B] / 128",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks 128] / [M4B]",
      "J. R. R. Tolkien - The Hobbit English M4B [14 tracks M4B] 128",
      "J. R. R. Tolkien - [Middle Earth \u0660\u0661] - The Hobbit English M4B"
    ].each_with_index do |valid_title, idx|
      ok_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: "Middle Earth", book_type: :audiobook)
      ok_request = Request.create!(book: ok_book, user: @user, status: :searching, language: "en")
      ok_candidate = ok_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: valid_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:bitrateok#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      ok_candidate.calculate_score!

      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(ok_request)

        assert selection.success?, "#{valid_title}: #{selection.reason}"
        assert_equal ok_candidate, selection.search_result, valid_title
      end
    end

    neg_series_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook, series: "Middle Earth", series_position: "-1")
    neg_series_request = Request.create!(book: neg_series_book, user: @user, status: :searching, language: "en")
    [
      "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth -01] [MP3\u2212128kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth -01] [MP3 \u2212.5 hours]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth -01] [MP3\u2212128kbps]"
    ].each_with_index do |bad_title, idx|
      sr = neg_series_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 200 - idx,
        magnet_url: "magnet:?xt=urn:btih:negseriesbad#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
    end
    neg_series_ok = neg_series_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth -01] [128kbps]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:negseriesok",
      confidence_score: nil,
      detected_language: nil
    )
    neg_series_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(neg_series_request)

      assert selection.success?, selection.reason.to_s
      assert_equal neg_series_ok, selection.search_result
    end

    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    codec_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    codec_request = Request.create!(book: codec_book, user: @user, status: :searching, language: "en")
    [
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from [M4B] | [MP3] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A [retail ALAC] to M4A 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A (retail ALAC) to M4A 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC -> MP3] 640-960kbps VBR.zip",
      "J. R. R. Tolkien - The Hobbit English Audiobook [from FLAC -> ALAC -> MP3] 640-960kbps VBR.zip",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A-source [FLAC/ALAC, retail] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A-src [FLAC | ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC-source 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC -> ALAC -> [M4A VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC and MP3] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook [from FLAC -> ALAC and MP3] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC -> ?] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC -> [ALAC -> ?] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [ALAC -> ?] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [MP3 to (ALAC -> ?) VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [MP3 to (ALAC => ?) VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [MP3 to (ALAC ⇒ ?) VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [(ALAC -> ?) VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [(MP3 -> ALAC) MP3] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [ALAC to (MP3 -> ALAC) MP3] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC to (MP3 -> ALAC) and MP3] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC to (ALAC) to (?)] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC to (ALAC) to ()] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to (ALAC) to (?) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to (ALAC) to 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to (ALAC) to (?? (ALAC)) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to (ALAC) to [ALAC 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to (ALAC) to [VBR ALAC 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to (ALAC) to [(ALAC) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from M4B to [VBR MP3 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC (from M4B to [VBR MP3) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from M4B to (VBR MP3 [ALAC) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from M4B to (?? (MP3)) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC (from M4B to VBR MP3) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC [from M4B to VBR MP3] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from M4B to (VBR MP3) to [ALAC 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from M4B to (VBR MP3) to (?? (ALAC)) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from M4B to VBR MP3 to (?? (ALAC)) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from M4B to VBR 128 kbps MP3 to (?? (ALAC)) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC from M4B to VBR 128kb/s MP3 to (?? (ALAC)) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC [from M4B to (VBR MP3) to [ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook (from MP3 to VBR [ALAC) 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit [Discussion Questions] English M4B",
      "J. R. R. Tolkien - The Hobbit [Easy Reader] English M4B",
      "J. R. R. Tolkien - The Hobbit [Stage Reading] English M4B",
      "J. R. R. Tolkien - The Hobbit English M4B-ShortenedText-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-SimplifiedText-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-abridgedreading-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-shortenedreading-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B-Condensation-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit \u279c [Vampire Hunters] English M4B",
      "J. R. R. Tolkien - The Hobbit ; [Vampire Hunters] English M4B",
      "J. R. R. Tolkien - The Hobbit English MP3 [2024] / [128] [deadbeef]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [2024] \u279c [128] [deadbeef]",
      "J. R. R. Tolkien - The Hobbit English MP3 | [1 file] [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 file] | [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1/1] | [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 file] / [128] [deadbeef]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 file] / [Unabridged] [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 file] / English 128",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 disc] / [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1/1] / [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 / [1 file] [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 \u2215 [1 file] [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 file] / 128",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [128] [64]",
      "J. R. R. Tolkien - The Hobbit English MP3 [128] [1 file] [64]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [02]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1/1] [02]",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC to (ALAC) to [?]] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 | retail 1,5 hours] [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [retail |] [128]",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 [retail ->] [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 | retail] [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 -> retail] [128]",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) [MP3 -> retail] [128]",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC -> ? MP3] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) [02] M4B",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) retail [02] M4B",
      "J. R. R. Tolkien - The Hobbit English from CD 2001 retail [02] M4B",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 retail [02]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 -> retail [02]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 => retail [02]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 ⇒ retail [02]",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 -> retail [128]",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 => retail [128]",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 ⇒ retail [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [retail] [02]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [retail] [128] [64]",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC -> ? 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook [ALAC] -> ? 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC MP3] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC M4B] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit -> [Peter Pan] English M4B",
      "J. R. R. Tolkien - The Hobbit => [Peter Pan] English M4B"
    ].each_with_index do |bad_title, idx|
      sr = codec_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 200 - idx,
        magnet_url: "magnet:?xt=urn:btih:codecbad#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
    end
    codec_ok = codec_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English Audiobook from [M4B] | [ALAC] 640-960kbps VBR.m4a",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:codecokpipe",
      confidence_score: nil,
      detected_language: nil
    )
    codec_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(codec_request)

      assert selection.success?, selection.reason.to_s
      assert_equal codec_ok, selection.search_result
    end

    [
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> M4A -> ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook [from FLAC -> M4A -> ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> MP3] -> [ALAC VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC-source [M4B] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook M4A-source 64-128kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit [Read by Maria Eduarda Alves Martins Silva] English M4B",
      "J. R. R. Tolkien - The Hobbit [Read by John Richard William David Edward Smith] English M4B",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC -> ?] [ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook ALAC -> ? [ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC -> ALAC VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [MP3 -> ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [ALAC to (MP3 -> ALAC) VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to [(MP3 -> ALAC) VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC to (MP3 -> ALAC) VBR] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC to (MP3) to (ALAC)] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) M4B",
      "J. R. R. Tolkien - The Hobbit English from CD 2001 M4B",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) retail M4B",
      "J. R. R. Tolkien - The Hobbit English from CD 2001 retail M4B",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) MP3 retail [128]",
      "J. R. R. Tolkien - The Hobbit English from CD 2001 MP3 retail [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 retail [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 [retail] [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] MP3 (retail) [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 retail] [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] [retail | MP3] [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] [MP3 1,5 hours] [128]",
      "J. R. R. Tolkien - The Hobbit English from CD (2001) [MP3 1,5 hours] [128]",
      "J. R. R. Tolkien - The Hobbit English [File 1/1] [retail | MP3 1,5 hours] [128]",
      "J. R. R. Tolkien - The Hobbit English Audiobook from FLAC to (ALAC) to (?? (ALAC)) [ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English Audiobook from [FLAC to (ALAC) to [?]] [ALAC] 640-960kbps VBR.m4a",
      "J. R. R. Tolkien - The Hobbit English MP3 [1 file] [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [128] [1 file]",
      "J. R. R. Tolkien - The Hobbit English MP3 [1/1] [128]",
      "J. R. R. Tolkien - The Hobbit English MP3 [128] [1/1]",
      "J. R. R. Tolkien - The Hobbit English MP3 [2 CDs] [2024] [128]",
      "J. R. R. Tolkien - The Hobbit - [Andy Serkis] English M4B"
    ].each_with_index do |valid_title, idx|
      ok_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Andy Serkis", book_type: :audiobook)
      ok_request = Request.create!(book: ok_book, user: @user, status: :searching, language: "en")
      ok_candidate = ok_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: valid_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:codecvalid#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      ok_candidate.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(ok_request)

        assert selection.success?, "#{valid_title}: #{selection.reason}"
        assert_equal ok_candidate, selection.search_result, valid_title
      end
    end

    lotr_book = Book.create!(
      title: "The Fellowship of the Ring",
      author: "J. R. R. Tolkien",
      series: "The Lord of the Rings",
      series_position: "1",
      book_type: :audiobook
    )
    lotr_request = Request.create!(book: lotr_book, user: @user, status: :searching, language: "en")
    [
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 2] M4B",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1-1] M4B",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1 and 1] M4B",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1 / 1] M4B",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Tome 1 \u00e0 1] M4B [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings 1 \u00e0 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings 1 \u279c 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [Unabridged] [; 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [Unabridged] [\u279c 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings 1 and 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings 1 - 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] ; retail [Book 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B [The Lord of the Rings] [Unabridged] ; [Book 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] 128 [Book 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [and] [Book 1] M4B [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3; 128] [Book 1] M4B [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 128] [64] [Book 1] M4B",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] + [Book 1] M4B",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Bonus] [Book 1] M4B"
    ].each_with_index do |bad_title, idx|
      sr = lotr_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100 - idx,
        magnet_url: "magnet:?xt=urn:btih:lotrbad#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
    end
    lotr_ok = lotr_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [Unabridged] [Book 1] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:lotrok1",
      confidence_score: nil,
      detected_language: nil
    )
    lotr_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(lotr_request)

      assert selection.success?, selection.reason.to_s
      assert_equal lotr_ok, selection.search_result
    end

    [
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] [MP3 128] [Book 1] M4B",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings] 128 MP3 [Book 1] M4B",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [MP3 128] [Book 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [128 MP3] [Book 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [MP3] [128] [Book 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] [Unabridged] [Book 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] 128 MP3 [Book 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English M4B-NODE-xpost.m4b [The Lord of the Rings] MP3 128 [Book 1] [deadbeef]",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings 1 and 8.5 hrs] M4B",
      "J. R. R. Tolkien - The Fellowship of the Ring English [The Lord of the Rings 1,0] M4B"
    ].each_with_index do |valid_title, idx|
      lotr_codec_gap_book = Book.create!(
        title: "The Fellowship of the Ring",
        author: "J. R. R. Tolkien",
        series: "The Lord of the Rings",
        series_position: "1",
        book_type: :audiobook
      )
      lotr_codec_gap_request = Request.create!(book: lotr_codec_gap_book, user: @user, status: :searching, language: "en")
      lotr_codec_gap_ok = lotr_codec_gap_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: valid_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:lotrcodecgapok#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      lotr_codec_gap_ok.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(lotr_codec_gap_request)

        assert selection.success?, "#{valid_title}: #{selection.reason}"
        assert_equal lotr_codec_gap_ok, selection.search_result, valid_title
      end
    end
  end

  test "auto-select skips checksum-hidden forbidden series separators, long-gap position lists, metadata-like scene groups, companion maps, alternate finales, mixed-case bare narrators, and over-cap author illustrator credits" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])

    series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Middle Earth",
      series_position: "1",
      book_type: :audiobook
    )
    series_request = Request.create!(book: series_book, user: @user, status: :searching, language: "en")
    [
      "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth] [Unabridged] [; 1] [deadbeef]",
      "J. R. R. Tolkien - The Hobbit English M4B [Middle Earth 1] [/ 1] [deadbeef]",
      "J. R. R. Tolkien - The Hobbit English M4B-NODE-xpost.m4b [Middle Earth 1 and#{' ' * 49}1] [deadbeef]"
    ].each_with_index do |title, idx|
      sr = series_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:seriesbad#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
    end
    assert_no_enqueued_jobs(only: DownloadJob) do
      selection = AutoSelectService.call(series_request)
      assert_not selection.success?
    end

    ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, book_type: :ebook)
    ebook_request = Request.create!(book: ebook, user: @user, status: :searching, language: "en")
    [
      "J. R. R. Tolkien - The Hobbit English EPUB-ILLUSTRATED (retail)",
      "J. R. R. Tolkien - The Hobbit English EPUB-CHAPTERED-xpost.epub [retail]",
      "J. R. R. Tolkien - The Hobbit English EPUB.CHAPTERED.epub [retail]",
      "J. R. R. Tolkien - The Hobbit English EPUB CHAPTERED.epub [retail]",
      "J. R. R. Tolkien - The Hobbit English [Printable Maps 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Middle Earth Maps 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [middleearthmaps 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English EPUB-middleearthmaps-xpost.epub [retail]",
      "J. R. R. Tolkien - The Hobbit English [Answer Key 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Solution Manual 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Reading Questions 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Supplemental Material 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Reading Exercises 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Classroom Activities 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Vocabulary Builder 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Teacher Training 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Missing Pages 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Visual Novel 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Role-Playing Game 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Role Playing Game 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Roleplay Game 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Party Game 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Computer Game 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Console Game 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Point and Click Games 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Matching Tiles 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [DLC 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Core Rules 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Campaign Module 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Atlas of Middle Earth 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Making Of 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Miniatures 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Dungeon Crawl 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Learning Cards 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Action Figures 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Memory Match 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Word Search 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Instructor's Manual 01] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Instructor\u02BCs Manual 01] EPUB"
    ].each_with_index do |title, idx|
      sr = ebook_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:ebookbad#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
    end
    ebook_ok = ebook_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - [Middle Earth 01] - The Hobbit English EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:ebookok",
      provider_payload: { "series" => "Middle Earth" },
      confidence_score: nil,
      detected_language: nil
    )
    ebook_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(ebook_request)
      assert selection.success?, selection.reason.to_s
      assert_equal ebook_ok, selection.search_result
    end

    proper_ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, book_type: :ebook)
    proper_ebook_request = Request.create!(book: proper_ebook, user: @user, status: :searching, language: "en")
    proper_ebook_ok = proper_ebook_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English EPUB-PROPER (retail)",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:properebookok",
      confidence_score: nil,
      detected_language: nil
    )
    proper_ebook_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(proper_ebook_request)
      assert selection.success?, selection.reason.to_s
      assert_equal proper_ebook_ok, selection.search_result
    end

    audiobook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, narrator: nil, book_type: :audiobook)
    audio_request = Request.create!(book: audiobook, user: @user, status: :searching, language: "en")
    [
      "J. R. R. Tolkien - The Hobbit English M4B_CHAPTERED-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B.CHAPTERED-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English M4B CHAPTERED-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit [English] M4B [CHAPTERED]-xpost.m4b [retail]",
      "J. R. R. Tolkien - The Hobbit English [Alternate Finale] M4B",
      "J. R. R. Tolkien - The Hobbit English M4B [Answer Key]",
      "J. R. R. Tolkien - The Hobbit English M4B [Solution Manual]",
      "J. R. R. Tolkien - The Hobbit English [Reading Questions] M4B",
      "J. R. R. Tolkien - The Hobbit English [Supplemental Material] M4B",
      "J. R. R. Tolkien - The Hobbit English [Reading Exercises] M4B",
      "J. R. R. Tolkien - The Hobbit English [Classroom Activities] M4B",
      "J. R. R. Tolkien - The Hobbit English [Vocabulary Builder] M4B",
      "J. R. R. Tolkien - The Hobbit English [Teacher Training] M4B",
      "J. R. R. Tolkien - The Hobbit English [Listening Practice] M4B",
      "J. R. R. Tolkien - The Hobbit English [Role-Playing Game] M4B",
      "J. R. R. Tolkien - The Hobbit English [Role Playing Game] M4B",
      "J. R. R. Tolkien - The Hobbit English [Roleplay Game] M4B",
      "J. R. R. Tolkien - The Hobbit English [Word Search] M4B",
      "J. R. R. Tolkien - The Hobbit English [Party Game] M4B",
      "J. R. R. Tolkien - The Hobbit English [Memory Match] M4B",
      "J. R. R. Tolkien - The Hobbit English [Computer Game] M4B",
      "J. R. R. Tolkien - The Hobbit English [Reading Group] M4B",
      "J. R. R. Tolkien - The Hobbit English [Character Profiles] M4B",
      "J. R. R. Tolkien - The Hobbit English [Character Dossier] M4B",
      "J. R. R. Tolkien - The Hobbit English [Reader Response] M4B",
      "J. R. R. Tolkien - The Hobbit English [Key Takeaways] M4B",
      "J. R. R. Tolkien - The Hobbit English [Thematic Exploration] M4B",
      "[English] J. R. R. Tolkien - The Hobbit [Scholarly Article] M4B",
      "J. R. R. Tolkien - The Hobbit English [Midterm Exam] M4B",
      "J. R. R. Tolkien - The Hobbit English [Debate Brief] M4B",
      "J. R. R. Tolkien - The Hobbit English [R\u00E9sum\u00E9 D\u00E9taill\u00E9] M4B",
      "J. R. R. Tolkien - The Hobbit English [Comentario Literario] M4B",
      "J. R. R. Tolkien - The Hobbit English [\u041E\u0431\u0437\u043E\u0440 \u041A\u043D\u0438\u0433\u0438] M4B",
      "J. R. R. Tolkien - The Hobbit English [Literarische Besprechung] M4B",
      "J. R. R. Tolkien - The Hobbit English [#64\u2013128kbps] M4B",
      "J. R. R. Tolkien - The Hobbit English [128~192kbps] [Retail] EPUB",
      "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 2-9 of 9] MP3",
      "J. R. R. Tolkien - The Hobbit English [JOhn SMith] M4B",
      "J. R. R. Tolkien - The Hobbit English [JohN SmitH] M4B"
    ].each_with_index do |title, idx|
      sr = audio_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:audiobad#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
    end
    usenet_chaptered_bad = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED [retail]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-chaptered.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    usenet_chaptered_bad.calculate_score!
    leading_usenet_chaptered_bad = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "[CHAPTERED] J. R. R. Tolkien - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-leading-chaptered.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    leading_usenet_chaptered_bad.calculate_score!
    audio_ok = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B-CHAPTERED 64kbps",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:audiook",
      confidence_score: nil,
      detected_language: nil
    )
    audio_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(audio_request)
      assert selection.success?, selection.reason.to_s
      assert_equal audio_ok, selection.search_result
    end

    starborn = Book.create!(title: "Starborn", author: "John Martin Smith", series: nil, book_type: :ebook)
    starborn_request = Request.create!(book: starborn, user: @user, status: :searching, language: "en")
    [
      "John Martin Smith - Starborn English [Illustrated by Alan Lee and John Martin Smith, Retail] EPUB",
      "John Martin Smith - Starborn English [Illustrated by Alan Lee, John Martin Smith (Retail)] EPUB",
      "John Martin Smith - Starborn English Illustrated by Alan Lee, John Martin Smith (Retail) EPUB",
      "John Martin Smith - Starborn English Illustrated by Alan Lee, John Martin Smith EPUB",
      "John Martin Smith - Starborn English Illustrated by Alan Lee, John#{' ' * 100}Martin Smith EPUB",
      "John Martin Smith - Starborn [English] [Illustrated by Alan Lee, John.Martin.Smith] EPUB",
      "John Martin Smith - Starborn [English] [Illustrated by Alan Lee, John_Martin_Smith] EPUB",
      "John Martin Smith - Starborn English [Illustrated by Alan Lee, John Martin Smith EPUB]",
      "John Martin Smith - Starborn English [Illustrated by John Martin Smith] EPUB"
    ].each_with_index do |title, idx|
      sr = starborn_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:starbornbad#{idx}",
        confidence_score: nil,
        detected_language: nil
      )
      sr.calculate_score!
    end
    starborn_ok = starborn_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "John Martin Smith - Starborn English [Illustrated by Alan Lee (Retail)] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:starbornok",
      confidence_score: nil,
      detected_language: nil
    )
    starborn_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(starborn_request)
      assert selection.success?, selection.reason.to_s
      assert_equal starborn_ok, selection.search_result
    end

    chaptered_author_book = Book.create!(title: "The Hobbit", author: "John Chaptered", book_type: :audiobook)
    chaptered_author_request = Request.create!(book: chaptered_author_book, user: @user, status: :searching, language: "en")
    chaptered_author_ok = chaptered_author_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Hobbit - John Chaptered English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-author.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    chaptered_author_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(chaptered_author_request)
      assert selection.success?, selection.reason.to_s
      assert_equal chaptered_author_ok, selection.search_result
    end

    abbrev_author_book = Book.create!(title: "The Hobbit", author: "John Chaptered", book_type: :audiobook)
    abbrev_author_request = Request.create!(book: abbrev_author_book, user: @user, status: :searching, language: "en")
    abbrev_author_ok = abbrev_author_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Hobbit - J. Chaptered English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-j-author.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    abbrev_author_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(abbrev_author_request)
      assert selection.success?, selection.reason.to_s
      assert_equal abbrev_author_ok, selection.search_result
    end

    reversed_author_book = Book.create!(title: "The Hobbit", author: "John Chaptered", book_type: :audiobook)
    reversed_author_request = Request.create!(book: reversed_author_book, user: @user, status: :searching, language: "en")
    cross_bracket_author_bad = reversed_author_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "[CHAPTERED] John - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-cross-author.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    cross_bracket_author_bad.calculate_score!
    forward_bracket_author_bad = reversed_author_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "John [CHAPTERED] - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-forward-bracket-author.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    forward_bracket_author_bad.calculate_score!
    reversed_author_ok = reversed_author_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Chaptered, John - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-rev-author.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    reversed_author_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(reversed_author_request)
      assert selection.success?, selection.reason.to_s
      assert_equal reversed_author_ok, selection.search_result
    end

    article_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "The Chaptered Tales",
      series_position: "1",
      book_type: :audiobook
    )
    article_series_request = Request.create!(book: article_series_book, user: @user, status: :searching, language: "en")
    cross_bracket_series_bad = article_series_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "[CHAPTERED] Tales 01 J. R. R. Tolkien - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-cross-series.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    cross_bracket_series_bad.calculate_score!
    article_series_ok = article_series_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "[Chaptered Tales 01] J. R. R. Tolkien - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-article-series.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    article_series_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(article_series_request)
      assert selection.success?, selection.reason.to_s
      assert_equal article_series_ok, selection.search_result
    end

    spelling_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    spelling_request = Request.create!(book: spelling_book, user: @user, status: :searching, language: "en")
    spelling_ok = spelling_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Read by Tori Spelling] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:torispelling",
      confidence_score: nil,
      detected_language: nil
    )
    spelling_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(spelling_request)
      assert selection.success?, selection.reason.to_s
      assert_equal spelling_ok, selection.search_result
    end

    middle_initial_book = Book.create!(title: "The Hobbit", author: "John Chaptered", series: "The Legend (Saga)", series_position: "1", book_type: :audiobook)
    middle_initial_request = Request.create!(book: middle_initial_book, user: @user, status: :searching, language: "en")
    unrelated_paren_bad = middle_initial_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "John [CHAPTERED] - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-unrelated-paren.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    unrelated_paren_bad.calculate_score!
    middle_initial_ok = middle_initial_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. Chaptered - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-jr-author.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    middle_initial_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(middle_initial_request)
      assert selection.success?, selection.reason.to_s
      assert_equal middle_initial_ok, selection.search_result
    end

    chaptered_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Chaptered Tales",
      series_position: "1",
      book_type: :audiobook
    )
    chaptered_series_request = Request.create!(book: chaptered_series_book, user: @user, status: :searching, language: "en")
    chaptered_series_ok = chaptered_series_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Chaptered Tales 01] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-series.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    chaptered_series_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(chaptered_series_request)
      assert selection.success?, selection.reason.to_s
      assert_equal chaptered_series_ok, selection.search_result
    end

    accented_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Éclectique (Chaptered)",
      series_position: "1",
      book_type: :audiobook
    )
    accented_series_request = Request.create!(book: accented_series_book, user: @user, status: :searching, language: "en")
    accented_series_ok = accented_series_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "[Eclectique (Chaptered) 01] J. R. R. Tolkien - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-accented-series.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    accented_series_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(accented_series_request)
      assert selection.success?, selection.reason.to_s
      assert_equal accented_series_ok, selection.search_result
    end

    fullwidth_series_book = Book.create!(
      title: "The Hobbit",
      author: "J. R. R. Tolkien",
      series: "Éclectique \uFF08Chaptered\uFF09",
      series_position: "1",
      book_type: :audiobook
    )
    fullwidth_series_request = Request.create!(book: fullwidth_series_book, user: @user, status: :searching, language: "en")
    fullwidth_series_ok = fullwidth_series_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "[Eclectique \uFF08Chaptered\uFF09 01] J. R. R. Tolkien - The Hobbit English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: nil,
      download_url: "http://example.com/hobbit-fullwidth-series.nzb",
      confidence_score: nil,
      detected_language: nil
    )
    fullwidth_series_ok.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(fullwidth_series_request)
      assert selection.success?, selection.reason.to_s
      assert_equal fullwidth_series_ok, selection.search_result
    end
  end

  test "reassesses pre-upgrade persisted auto_select_allowed false rows during fallback selection while preserving format and derivative vetoes" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [ "pdf" ])
    SettingsService.set(:ebook_preferred_formats, [])

    book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, book_type: :ebook)
    request = Request.create!(book: book, user: @user, status: :searching, language: "en")

    rejected_format = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English PDF",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 50,
      magnet_url: "magnet:?xt=urn:btih:staleformatpdf",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_derivative = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit Study Guide English EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 40,
      magnet_url: "magnet:?xt=urn:btih:stalederiv",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_missing_pages = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Missing Pages 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 35,
      magnet_url: "magnet:?xt=urn:btih:stalemissingpages",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_visual_novel = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Visual Novel 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 30,
      magnet_url: "magnet:?xt=urn:btih:stalevisualnovel",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_rpg = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Role-Playing Game 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 28,
      magnet_url: "magnet:?xt=urn:btih:stalerpg",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_roleplay = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Roleplay Game 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 27,
      magnet_url: "magnet:?xt=urn:btih:staleroleplay",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_party_game = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Party Game 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalepartygame",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )

    stale_console_game = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Console Game 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:staleconsolegame",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )

    stale_point_and_click = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Point and Click Games 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalepointclick",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_matching_tiles = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Matching Tiles 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalematchingtiles",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_dlc = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [DLC 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:staledlc",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => true,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_core_rules = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Core Rules 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalecorerules",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_campaign_module = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Campaign Module 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalecampaignmodule",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_atlas = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Atlas of Middle Earth 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:staleatlas",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_making_of = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Making Of 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalemakingof",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_miniatures = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Miniatures 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:staleminiatures",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_dungeon_crawl = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Dungeon Crawl 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:staledungeoncrawl",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_learning_cards = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Learning Cards 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalelearningcards",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_action_figures = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Action Figures 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:staleactionfigures",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_series = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - [Middle Earth 01] - The Hobbit English EPUB",
      indexer: "TestIndexer",
      status: :rejected,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:staleseries",
      provider_payload: { "series" => "Middle Earth" },
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "author_title",
        "search_penalty" => 0
      }
    )

    assert_enqueued_with(job: DownloadJob) do
      outcome = request.send(:attempt_next_candidate!, failure_reason: "tracker error")
      assert_equal :selected_next, outcome
    end

    assert stale_series.reload.selected?
    assert_equal true, stale_series.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_series.score_breakdown["scorer_version"]
    assert_equal "author_title", stale_series.score_breakdown["search_attempt"]
    assert_equal false, rejected_format.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_derivative.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_missing_pages.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_visual_novel.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_rpg.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_roleplay.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_party_game.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_console_game.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_point_and_click.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_matching_tiles.reload.score_breakdown["auto_select_allowed"]
    assert_not stale_dlc.reload.selected?
    assert_equal false, stale_core_rules.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_campaign_module.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_atlas.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_making_of.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_miniatures.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_dungeon_crawl.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_learning_cards.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_action_figures.reload.score_breakdown["auto_select_allowed"]

    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    audio_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, narrator: "Andy Serkis", book_type: :audiobook)
    audio_request = Request.create!(book: audio_book, user: @user, status: :searching, language: "en")
    stale_word_search = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Word Search] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalewordsearch",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_memory_match = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Memory Match] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalememorymatch",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_reading_group = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Reading Group] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalereadinggroup",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_character_profiles = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Character Profiles] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalecharprofiles",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_key_takeaways = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Key Takeaways] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalekeytakeaways",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_scholarly = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "[English] J. R. R. Tolkien - The Hobbit [Scholarly Article] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalescholarly",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_debate_brief = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Debate Brief] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:staledebatebrief",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_russian_review = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [\u041E\u0431\u0437\u043E\u0440 \u041A\u043D\u0438\u0433\u0438] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalerussianreview",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_hash_bitrate = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [#64\u2013128kbps] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:stalehashbitrate",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_epub_bitrate = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [128~192kbps] [Retail] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 26,
      magnet_url: "magnet:?xt=urn:btih:staleepubbitrate",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    stale_audio_narrator = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B",
      indexer: "TestIndexer",
      status: :rejected,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:staleaudionarrator",
      confidence_score: 96,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown",
        "search_attempt" => "title_only",
        "search_penalty" => 3
      }
    )
    assert_enqueued_with(job: DownloadJob) do
      outcome = audio_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
      assert_equal :selected_next, outcome
    end
    assert stale_audio_narrator.reload.selected?
    assert_equal true, stale_audio_narrator.score_breakdown["auto_select_allowed"]
    assert_equal 3, stale_audio_narrator.score_breakdown["search_penalty"]
    assert_equal false, stale_word_search.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_memory_match.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_reading_group.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_character_profiles.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_key_takeaways.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_scholarly.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_debate_brief.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_russian_review.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_hash_bitrate.reload.score_breakdown["auto_select_allowed"]
    assert_equal false, stale_epub_bitrate.reload.score_breakdown["auto_select_allowed"]

    cd_set_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, narrator: nil, book_type: :audiobook)
    cd_set_request = Request.create!(book: cd_set_book, user: @user, status: :searching, language: "en")
    cd_set_incomplete = cd_set_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 2-9 of 9] MP3",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 30,
      magnet_url: "magnet:?xt=urn:btih:cdsetincomplete",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => true,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )
    cd_set_complete = cd_set_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Unabridged] [CDs 1-9 of 9] MP3",
      indexer: "TestIndexer",
      status: :rejected,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:cdsetcomplete",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => true,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )
    assert_enqueued_with(job: DownloadJob) do
      outcome = cd_set_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
      assert_equal :selected_next, outcome
    end
    assert cd_set_complete.reload.selected?
    assert_not cd_set_incomplete.reload.selected?

    [
      "J. R. R. Tolkien - The Hobbit English [128-192kbps] [Retail] M4B",
      "J. R. R. Tolkien - The Hobbit English [128~192kbps] [Retail] M4B",
      "J. R. R. Tolkien - The Hobbit English [128-192kbps].m4b",
      "[English] J. R. R. Tolkien - The Hobbit [128\u2013192kbps].m4b"
    ].each_with_index do |title, idx|
      bitrate_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, narrator: nil, book_type: :audiobook)
      bitrate_request = Request.create!(book: bitrate_book, user: @user, status: :searching, language: "en")
      bitrate_result = bitrate_request.search_results.create!(
        guid: SecureRandom.uuid,
        title: title,
        indexer: "TestIndexer",
        status: :rejected,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:bitraterange#{idx}",
        confidence_score: 99,
        detected_language: "en",
        score_breakdown: {
          "title" => 100,
          "author" => 100,
          "language" => 100,
          "format" => 100,
          "health" => 90,
          "auto_select_allowed" => true,
          "file_size_adjustment" => 0,
          "file_size_status" => "unknown"
        }
      )
      assert_enqueued_with(job: DownloadJob) do
        outcome = bitrate_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
        assert_equal :selected_next, outcome
      end
      assert bitrate_result.reload.selected?, title
    end

    isolated_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, narrator: "Rob Inglis", book_type: :audiobook)
    isolated_request = Request.create!(book: isolated_book, user: @user, status: :searching, language: "en")
    bad_stale = isolated_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 30,
      size_bytes: 80.megabytes,
      magnet_url: "magnet:?xt=urn:btih:brokenstale",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: { "file_size_adjustment" => 0, "file_size_status" => "within" }
    )
    good_stale = isolated_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      size_bytes: 10.megabytes,
      magnet_url: "magnet:?xt=urn:btih:goodstale",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: { "auto_select_allowed" => false }
    )
    SettingsService.set(:audiobook_max_file_size, "20MB")
    original_parse = ReleaseParserService.method(:parse)
    ReleaseParserService.stub(:parse, lambda { |title, **kwargs|
      raise Regexp::TimeoutError, "simulated parser timeout" if title.include?("Andy Serkis")

      original_parse.call(title, **kwargs)
    }) do
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(isolated_request)
        assert selection.success?, selection.reason.to_s
        assert_equal good_stale, selection.search_result
      end
    end
    SettingsService.set(:audiobook_max_file_size, "")

    eval_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, narrator: "Rob Inglis", book_type: :audiobook)
    eval_request = Request.create!(book: eval_book, user: @user, status: :searching, language: "en")
    eval_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 30,
      magnet_url: "magnet:?xt=urn:btih:evalbroken",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {}
    )
    eval_good = eval_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:evalgood",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: { "auto_select_allowed" => false }
    )
    ReleaseParserService.stub(:parse, lambda { |title, **kwargs|
      raise Regexp::TimeoutError, "simulated eval parser timeout" if title.include?("Andy Serkis")

      original_parse.call(title, **kwargs)
    }) do
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(eval_request)
        assert selection.success?, selection.reason.to_s
        assert_equal eval_good, selection.search_result
      end
    end
  end

  test "refreshes pre-upgrade stored approvals for sequels and rejects localized criticism bare tags during fallback selection" do
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    SettingsService.set(:audiobook_min_file_size, "")
    SettingsService.set(:audiobook_max_file_size, "")

    hobbit = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Rob Inglis", book_type: :audiobook)
    request = Request.create!(book: hobbit, user: @user, status: :searching, language: "en")

    stale_sequel = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English 64–128kbps #2 M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalesequelapproval",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => true,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )
    stale_ru_review = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Книжное Обозрение] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalerureview",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )
    stale_de_criticism = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Literaturkritik Kompakt] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:staledecriticism",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )
    valid_audiobook = request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validrobinglis",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 90,
        "auto_select_allowed" => false,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    assert_enqueued_with(job: DownloadJob) do
      outcome = request.send(:attempt_next_candidate!, failure_reason: "tracker error")
      assert_equal :selected_next, outcome
    end

    assert_equal false, stale_sequel.reload.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_sequel.score_breakdown["scorer_version"]
    assert_equal 0, stale_sequel.score_breakdown["title"]
    assert_not stale_sequel.selected?

    assert_equal false, stale_ru_review.reload.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_ru_review.score_breakdown["scorer_version"]
    assert_not stale_ru_review.selected?

    assert_equal false, stale_de_criticism.reload.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_de_criticism.score_breakdown["scorer_version"]
    assert_not stale_de_criticism.selected?

    assert_equal true, valid_audiobook.reload.score_breakdown["auto_select_allowed"]
    assert valid_audiobook.selected?
  end

  test "rejects localized condensation dramatization and study guide tags during fallback while preserving standalone Usenet chaptered audiobooks" do
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    SettingsService.set(:audiobook_min_file_size, "")
    SettingsService.set(:audiobook_max_file_size, "")
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "")

    hobbit_audio = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
    de_audio_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "David Nathan", book_type: :audiobook)
    de_audio_request = Request.create!(book: de_audio_book, user: @user, status: :searching, language: "de")
    stale_de_condensed = de_audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit German [Kompaktfassung Deutsch] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:staledecondensed",
      confidence_score: 100,
      detected_language: "de",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    valid_de_audio = de_audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit German [David Nathan] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validdeaudio",
      confidence_score: 99,
      detected_language: "de",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => false }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, de_audio_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, stale_de_condensed.reload.score_breakdown["auto_select_allowed"]
    assert valid_de_audio.reload.selected?

    ru_audio_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Владимир Левашёв", book_type: :audiobook)
    ru_audio_request = Request.create!(book: ru_audio_book, user: @user, status: :searching, language: "ru")
    stale_ru_drama = ru_audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit Russian [Звуковая Инсценировка] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalerudrama",
      confidence_score: 100,
      detected_language: "ru",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    valid_ru_audio = ru_audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit Russian [Владимир Левашёв] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validruaudio",
      confidence_score: 99,
      detected_language: "ru",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => false }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, ru_audio_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, stale_ru_drama.reload.score_breakdown["auto_select_allowed"]
    assert valid_ru_audio.reload.selected?

    hobbit_ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
    de_ebook_request = Request.create!(book: hobbit_ebook, user: @user, status: :searching, language: "de")
    stale_de_guide = de_ebook_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit German [Lektüreschlüssel Komplett 01] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:staledeguide",
      confidence_score: 100,
      detected_language: "de",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    valid_de_ebook = de_ebook_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - [Mittelerde 01] - The Hobbit German EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validdeebook",
      provider_payload: { "series" => "Mittelerde" },
      confidence_score: 99,
      detected_language: "de",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => false }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, de_ebook_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, stale_de_guide.reload.score_breakdown["auto_select_allowed"]
    assert valid_de_ebook.reload.selected?

    usenet_request = Request.create!(book: hobbit_audio, user: @user, status: :searching, language: "en")
    usenet_partial = usenet_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Chapter 2] M4B",
      indexer: "TestIndexer",
      status: :pending,
      download_url: "http://example.com/hobbit-chapter-2.nzb",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    usenet_chaptered = usenet_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English Unabridged [Chaptered] M4B",
      indexer: "TestIndexer",
      status: :pending,
      download_url: "http://example.com/hobbit-chaptered-format.nzb",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, usenet_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, usenet_partial.reload.score_breakdown["auto_select_allowed"]
    assert_equal true, usenet_chaptered.reload.score_breakdown["auto_select_allowed"]
    assert usenet_chaptered.selected?

    dot_usenet_request = Request.create!(book: hobbit_audio, user: @user, status: :searching, language: "en")
    dot_usenet_chaptered = dot_usenet_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English.Unabridged.[Chaptered].M4B",
      indexer: "TestIndexer",
      status: :pending,
      download_url: "http://example.com/hobbit-dot-chaptered.nzb",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, dot_usenet_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal true, dot_usenet_chaptered.reload.score_breakdown["auto_select_allowed"]
    assert dot_usenet_chaptered.selected?

    hg_audio = Book.create!(title: "The Hunger Games", author: "Suzanne Collins", series: "The Hunger Games", series_position: "1", book_type: :audiobook)
    hg_audio_request = Request.create!(book: hg_audio, user: @user, status: :searching, language: "en")
    stale_catching_fire = hg_audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Suzanne Collins - The Hunger Games English [Catching Fire] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalecatchingfire",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    valid_hg_audio = hg_audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Suzanne Collins - The Hunger Games English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validhgaudio",
      confidence_score: 98,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, hg_audio_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, stale_catching_fire.reload.score_breakdown["auto_select_allowed"]
    assert valid_hg_audio.reload.selected?

    twilight = Book.create!(title: "Twilight", author: "Stephenie Meyer", book_type: :audiobook)
    twilight_request = Request.create!(book: twilight, user: @user, status: :searching, language: "en")
    stale_midnight_sun = twilight_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Stephenie Meyer - Twilight English [Midnight Sun] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalemidnightsun",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    valid_twilight = twilight_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Stephenie Meyer - Twilight English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validtwilight",
      confidence_score: 98,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, twilight_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, stale_midnight_sun.reload.score_breakdown["auto_select_allowed"]
    assert valid_twilight.reload.selected?

    cz_request = Request.create!(book: hobbit_audio, user: @user, status: :searching, language: "cs")
    stale_cz_drama = cz_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit Czech [Dramatizovaná Četba] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:staleczdrama",
      confidence_score: 100,
      detected_language: "cs",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    valid_cz_audio = cz_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit Czech M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validczaudio",
      confidence_score: 98,
      detected_language: "cs",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, cz_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, stale_cz_drama.reload.score_breakdown["auto_select_allowed"]
    assert valid_cz_audio.reload.selected?

    hg_ebook = Book.create!(title: "The Hunger Games", author: "Suzanne Collins", series: nil, book_type: :ebook)
    hg_ebook_request = Request.create!(book: hg_ebook, user: @user, status: :searching, language: "en")
    stale_catching_fire_02 = hg_ebook_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Suzanne Collins - The Hunger Games English [Catching Fire 02] EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalecf02",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    valid_hg_ebook = hg_ebook_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Suzanne Collins - The Hunger Games English EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validhgebook",
      confidence_score: 98,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, hg_ebook_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, stale_catching_fire_02.reload.score_breakdown["auto_select_allowed"]
    assert valid_hg_ebook.reload.selected?

    hg_pretitle_request = Request.create!(book: hg_ebook, user: @user, status: :searching, language: "en")
    stale_pretitle_cf02 = hg_pretitle_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Suzanne Collins - [Catching Fire 02] - The Hunger Games English EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalepretitlecf02",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    valid_hg_pretitle = hg_pretitle_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Suzanne Collins - The Hunger Games English EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validhgpretitle",
      confidence_score: 98,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, hg_pretitle_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, stale_pretitle_cf02.reload.score_breakdown["auto_select_allowed"]
    assert valid_hg_pretitle.reload.selected?

    hobbit_pos0_ebook = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", series: nil, series_position: "0", book_type: :ebook)
    hobbit_pos0_request = Request.create!(book: hobbit_pos0_ebook, user: @user, status: :searching, language: "en")
    stale_lotr02 = hobbit_pos0_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - [Lord of the Rings 02] - The Hobbit English EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalelotr02",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    valid_hobbit_pos0 = hobbit_pos0_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:validhobbitpos0",
      confidence_score: 98,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, hobbit_pos0_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, stale_lotr02.reload.score_breakdown["auto_select_allowed"]
    assert valid_hobbit_pos0.reload.selected?

    multi_narrator_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "Rob Inglis, Andy Serkis", book_type: :audiobook)
    multi_narrator_request = Request.create!(book: multi_narrator_book, user: @user, status: :searching, language: "en")
    multi_narrator_chimera = multi_narrator_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:multinarratorchimera",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    multi_narrator_result = multi_narrator_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Andy Serkis].M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:multinarrator",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, multi_narrator_request.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, multi_narrator_chimera.reload.score_breakdown["auto_select_allowed"]
    assert_equal true, multi_narrator_result.reload.score_breakdown["auto_select_allowed"]
    assert multi_narrator_result.selected?

    [
      [ Book.create!(title: "The Hunger Games", author: "Suzanne Collins", book_type: :audiobook),
        "Suzanne Collins - [Catching Fire 01] - The Hunger Games English M4B",
        "Suzanne Collins - The Hunger Games English M4B" ],
      [ Book.create!(title: "Twilight", author: "Stephenie Meyer", book_type: :audiobook),
        "Stephenie Meyer - [Midnight Sun 01] - Twilight English M4B",
        "Stephenie Meyer - Twilight English M4B" ],
      [ Book.create!(title: "Oathbringer", author: "Brandon Sanderson", series: nil, series_position: "3", book_type: :ebook),
        "Brandon Sanderson - [The Hero of Ages 03] - Oathbringer English EPUB",
        "Brandon Sanderson - Oathbringer English EPUB" ]
    ].each_with_index do |(book, bad_title, good_title), idx|
      alt_req = Request.create!(book: book, user: @user, status: :searching, language: "en")
      bad_res = alt_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:altbad#{idx}",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
      )
      good_res = alt_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: good_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:altgood#{idx}",
        confidence_score: 98,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, alt_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, bad_res.reload.score_breakdown["auto_select_allowed"], bad_title
      assert good_res.reload.selected?, good_title
    end

    [
      "J. R. R. Tolkien - The Hobbit English Chaptered M4B",
      "J. R. R. Tolkien - The Hobbit English Chaptered.m4b",
      "J. R. R. Tolkien - The Hobbit English (Unabridged, Chaptered) M4B",
      "J. R. R. Tolkien - The Hobbit English M4B [Chaptered, 128 kbps]",
      "J. R. R. Tolkien - The Hobbit English [M4B Chaptered]",
      "J. R. R. Tolkien - The Hobbit English M4B [Unabridged/Chaptered]",
      "J. R. R. Tolkien - The Hobbit English M4B [Chaptered/Unabridged]",
      "J. R. R. Tolkien - The Hobbit English M4B [Chaptered/128 kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B [Chaptered|Unabridged]",
      "J. R. R. Tolkien - The Hobbit English M4B [Chaptered, 128 kbps]-[Unabridged]",
      "J. R. R. Tolkien - The Hobbit English M4B [Chaptered]-[Unabridged]",
      "J. R. R. Tolkien - The Hobbit English M4B [Unabridged]-[Chaptered]",
      "J. R. R. Tolkien - The Hobbit English M4B [Chaptered]-[128 kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B [Chaptered: 128 kbps]",
      "J. R. R. Tolkien - The Hobbit English M4B [Unabridged+Chaptered]",
      "J. R. R. Tolkien - The Hobbit English M4B [Unabridged&Chaptered]"
    ].each_with_index do |bare_title, idx|
      bare_req = Request.create!(book: hobbit_audio, user: @user, status: :searching, language: "en")
      bare_nzb = bare_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: bare_title,
        indexer: "TestIndexer",
        status: :pending,
        download_url: "http://example.com/hobbit-bare-chaptered-#{idx}.nzb",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, bare_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal true, bare_nzb.reload.score_breakdown["auto_select_allowed"], bare_title
      assert bare_nzb.selected?, bare_title
    end

    nested_xpost_req = Request.create!(book: hobbit_audio, user: @user, status: :searching, language: "en")
    nested_xpost_nzb = nested_xpost_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English M4B [Chaptered (128 kbps)]-xpost.m4b",
      indexer: "TestIndexer",
      status: :pending,
      download_url: "http://example.com/hobbit-nested-xpost.nzb",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    assert_no_enqueued_jobs(only: DownloadJob) do
      assert_equal :exhausted, nested_xpost_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, nested_xpost_nzb.reload.score_breakdown["auto_select_allowed"]

    inverted_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "de la Cruz, María Elena", book_type: :audiobook)
    inverted_req = Request.create!(book: inverted_book, user: @user, status: :searching, language: "en")
    inverted_partial = inverted_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [María Elena].M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:invpartial",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    inverted_full = inverted_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [de la Cruz María Elena].M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:invfull",
      confidence_score: 98,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, inverted_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, inverted_partial.reload.score_breakdown["auto_select_allowed"]
    assert inverted_full.reload.selected?

    jej_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "James Earl Jones", book_type: :audiobook)
    jej_req = Request.create!(book: jej_book, user: @user, status: :searching, language: "en")
    jej_conflict = jej_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [John Edward Jones] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:jejconflict",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    jej_valid = jej_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [J. E. Jones] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:jejvalid",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => false }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, jej_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, jej_conflict.reload.score_breakdown["auto_select_allowed"]
    assert jej_valid.reload.selected?

    [
      [ "AJ Beckles", "J. R. R. Tolkien - The Hobbit English [A.Q. Beckles] M4B" ],
      [ "Andrew Lewis Smith", "J. R. R. Tolkien - The Hobbit English [Al Smith] M4B" ],
      [ "Al Smith", "J. R. R. Tolkien - The Hobbit English [Alice Lee Smith] M4B" ],
      [ "Rob Inglis; Andy Serkis; Cher", "J. R. R. Tolkien - The Hobbit English [Rob Cher] M4B" ],
      [ "Rob Inglis and Cher", "J. R. R. Tolkien - The Hobbit English [Rob Cher] M4B" ],
      [ "Rob Inglis with Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B" ],
      [ "Rob Inglis alongside Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B" ],
      [ "Rob Inglis plus Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B" ],
      [ "Rob Inglis plays Bilbo Baggins", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B" ],
      [ "Rob Inglis als Bilbo Baggins", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B" ],
      [ "Rob Inglis como Bilbo Baggins", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B" ],
      [ "rob plays bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "Rob Plays Bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "ROB PLAYS BILBO", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "cher plus madonna", "J. R. R. Tolkien - The Hobbit English [Cher Madonna] M4B" ],
      [ "Cher Plus Madonna", "J. R. R. Tolkien - The Hobbit English [Cher Madonna] M4B" ],
      [ "rob als bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "rob como bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "rob alongside bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "Rob Inglis-Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B" ],
      [ "Rob Inglis-Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob I. Serkis] M4B" ],
      [ "Rob Inglis-Andy Serkis", "J. R. R. Tolkien - The Hobbit English [R. I. Serkis] M4B" ],
      [ "Rob Inglis- Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob I. A. Serkis] M4B" ],
      [ "Rob Inglis -Andy Serkis", "J. R. R. Tolkien - The Hobbit English [R. I. A. Serkis] M4B" ],
      [ "Rob Inglis- Serkis", "J. R. R. Tolkien - The Hobbit English [Rob I. Serkis] M4B" ],
      [ "Rob Portrays Bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "rob portrays bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "ROB PORTRAYS BILBO", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "Rob Is Bilbo", "J. R. R. Tolkien - The Hobbit English [Rob Bilbo] M4B" ],
      [ "Rob Inglis as Bilbo Baggins", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B" ],
      [ "Rob Inglis (Bilbo Baggins)", "J. R. R. Tolkien - The Hobbit English [Rob Baggins] M4B" ]
    ].each_with_index do |(narrator_value, bad_title), idx|
      bad_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: narrator_value, book_type: :audiobook)
      bad_req = Request.create!(book: bad_book, user: @user, status: :searching, language: "en")
      bad_row = bad_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        download_url: "http://example.com/bad-narr-#{idx}.nzb",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
      )
      assert_no_enqueued_jobs(only: DownloadJob) do
        assert_equal :exhausted, bad_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, bad_row.reload.score_breakdown["auto_select_allowed"], bad_title

      prov_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: nil, book_type: :audiobook)
      prov_req = Request.create!(book: prov_book, user: @user, status: :searching, language: "en")
      prov_row = prov_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        download_url: "http://example.com/bad-narr-prov-#{idx}.nzb",
        provider_payload: { "narrators" => [ narrator_value ] },
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
      )
      assert_no_enqueued_jobs(only: DownloadJob) do
        assert_equal :exhausted, prov_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, prov_row.reload.score_breakdown["auto_select_allowed"], "provider #{bad_title}"
    end

    lower_list_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: "rob inglis, andy serkis", book_type: :audiobook)
    lower_list_req = Request.create!(book: lower_list_book, user: @user, status: :searching, language: "en")
    fabricated_top = lower_list_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:robserkistop",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    real_second = lower_list_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:robinglissecond",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => false }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, lower_list_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, fabricated_top.reload.score_breakdown["auto_select_allowed"]
    assert real_second.reload.selected?

    prov_compact_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", narrator: nil, book_type: :audiobook)
    prov_compact_req = Request.create!(book: prov_compact_book, user: @user, status: :searching, language: "en")
    prov_compact_row = prov_compact_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "J. R. R. Tolkien - The Hobbit English [AJ Beckles] M4B",
      indexer: "TestIndexer",
      status: :pending,
      download_url: "http://example.com/aj-beckles-prov.nzb",
      provider_payload: { "narrators" => [ "A.J. Beckles" ] },
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, prov_compact_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal true, prov_compact_row.reload.score_breakdown["auto_select_allowed"]
    assert prov_compact_row.selected?

    [
      [ "Rob Inglis, Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Abridged] [Andy Serkis] M4B", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B" ],
      [ "Rob Inglis, Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Abridged Edition] [Andy Serkis] M4B", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B" ],
      [ "Rob Inglis, Full Cast", "J. R. R. Tolkien - The Hobbit English [Full Cast] M4B", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B" ],
      [ "Rob Inglis / Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Abridged] [Andy Serkis] M4B", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B" ],
      [ "Rob Inglis / Full Cast", "J. R. R. Tolkien - The Hobbit English [Full Cast] M4B", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B" ],
      [ "Rene\u0301e Smith", "J. R. R. Tolkien - The Hobbit English [Rene Smith] M4B", "J. R. R. Tolkien - The Hobbit English [Ren\u00E9e Smith] M4B" ],
      [ "Andre\u0301a Smith", "J. R. R. Tolkien - The Hobbit English [Andre Smith] M4B", "J. R. R. Tolkien - The Hobbit English [Andr\u00E9a Smith] M4B" ],
      [ "John Mun\u0303oz", "J. R. R. Tolkien - The Hobbit English [John Oz] M4B", "J. R. R. Tolkien - The Hobbit English [John Mu\u00F1oz] M4B" ],
      [ "Rob Inglis\u2014Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B" ],
      [ "Rob Inglis\u2013Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", "J. R. R. Tolkien - The Hobbit English [Andy Serkis] M4B" ],
      [ "Robert Downey Jr.", "J. R. R. Tolkien - The Hobbit English [Robert Jr.] M4B", "J. R. R. Tolkien - The Hobbit English [R. Downey Jr.] M4B" ],
      [ "Rob Inglis and\u00A0Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B" ],
      [ "Rob Inglis\u202FET\u202FAndy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B" ],
      [ "Rob Inglis\u2028Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B" ],
      [ "Rob Inglis und Andy Serkis", "J. R. R. Tolkien - The Hobbit English [Rob Serkis] M4B", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B" ],
      [ "Catherine O'Hara", "J. R. R. Tolkien - The Hobbit English [Catherine Hara] M4B", "J. R. R. Tolkien - The Hobbit English [Catherine O'Hara] M4B" ],
      [ "Daniel Day-Lewis", "J. R. R. Tolkien - The Hobbit English [Daniel Lewis] M4B", "J. R. R. Tolkien - The Hobbit English [Daniel Day-Lewis] M4B" ],
      [ "John O'Connor", "J. R. R. Tolkien - The Hobbit English [John Oliver Connor] M4B", "J. R. R. Tolkien - The Hobbit English [John O'Connor] M4B" ],
      [ "John O\uFF07Connor", "J. R. R. Tolkien - The Hobbit English [John Oliver Connor] M4B", "J. R. R. Tolkien - The Hobbit English [John O'Connor] M4B" ],
      [ "Robert Downey Jr", "J. R. R. Tolkien - The Hobbit English [Robert Jr] M4B", "J. R. R. Tolkien - The Hobbit English [Robert Downey Jr] M4B" ],
      [ "Rob Inglis, Cher, Madonna", "J. R. R. Tolkien - The Hobbit English [Rob Madonna] M4B", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B" ],
      [ "Rob Inglis, Cher, and Madonna", "J. R. R. Tolkien - The Hobbit English [Rob Madonna] M4B", "J. R. R. Tolkien - The Hobbit English [Rob Inglis] M4B" ]
    ].each_with_index do |(narrator_value, bad_title, good_title), idx|
      [ :book, :provider ].each do |source_kind|
        ranked_book = Book.create!(
          title: "The Hobbit",
          author: "J. R. R. Tolkien",
          narrator: source_kind == :book ? narrator_value : nil,
          book_type: :audiobook
        )
        ranked_req = Request.create!(book: ranked_book, user: @user, status: :searching, language: "en")
        payload = source_kind == :provider ? { "narrators" => [ narrator_value ] } : nil
        bad_row = ranked_req.search_results.create!(
          guid: SecureRandom.uuid,
          title: bad_title,
          indexer: "TestIndexer",
          status: :pending,
          seeders: 100,
          magnet_url: "magnet:?xt=urn:btih:rankedbad#{source_kind}#{idx}",
          provider_payload: payload,
          confidence_score: 100,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
        )
        good_row = ranked_req.search_results.create!(
          guid: SecureRandom.uuid,
          title: good_title,
          indexer: "TestIndexer",
          status: :pending,
          seeders: 25,
          magnet_url: "magnet:?xt=urn:btih:rankedgood#{source_kind}#{idx}",
          provider_payload: payload,
          confidence_score: 99,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => false }
        )
        assert_enqueued_with(job: DownloadJob) do
          assert_equal :selected_next, ranked_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
        end
        assert_equal false, bad_row.reload.score_breakdown["auto_select_allowed"], "#{source_kind} #{bad_title}"
        assert good_row.reload.selected?, "#{source_kind} #{good_title}"
      end
    end

    SettingsService.set(:ebook_approved_formats, [ "epub" ])
    [
      "J. R. R. Tolkien - The Hobbit English.wav",
      "J. R. R. Tolkien - The Hobbit English [WAV]",
      "J. R. R. Tolkien - The Hobbit English [ALAC]",
      "J. R. R. Tolkien - The Hobbit English WAV-GROUP-xpost.wav",
      "J. R. R. Tolkien - The Hobbit English [Audio CD] [128 kbps]-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English (75th Anniversary Edition) [Audio CD] [128 kbps]",
      "J. R. R. Tolkien - The Hobbit English retail-OPUS-xpost.zip [128 kbps]",
      "J. R. R. Tolkien - The Hobbit English [8 CDs] [128 kb/s]-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English [8 CDs] [128.kbps]-xpost.zip",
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
      "J. R. R. Tolkien - The Hobbit English retail-MP3V0-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3V2-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3JointStereo-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3LAME-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3VBRV0-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-MP3Pro-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ScannedCBZ-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBZDigital-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBZ2024-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBZRetail-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-RetailCBZ-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBZRip-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ScannedCBR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBRScans-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ScansCBR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBRC2C-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-C2CCBR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-NoAdsCBR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBRScansOCR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBRFullScan-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBRC2C300dpi-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English [\u0661\u0662\u0668 kbps]-xpost.zip"
    ].each_with_index do |audio_title, idx|
      ebook_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :ebook)
      ebook_req = Request.create!(book: ebook_book, user: @user, status: :searching, language: "en")
      audio_row = ebook_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: audio_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:ebookaudio#{idx}",
        confidence_score: 95,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 50, "health" => 100, "auto_select_allowed" => false }
      )
      epub_row = ebook_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "J. R. R. Tolkien - The Hobbit English EPUB",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:ebookepub#{idx}",
        confidence_score: 91,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, ebook_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, audio_row.reload.score_breakdown["auto_select_allowed"], audio_title
      assert epub_row.reload.selected?, audio_title
    end
    SettingsService.set(:ebook_approved_formats, [])

    SettingsService.set(:audiobook_approved_formats, [ "m4b" ])
    [
      "J. R. R. Tolkien - The Hobbit English (Kindle Edition)",
      "J. R. R. Tolkien - The Hobbit English [Kindle Edition] (retail)",
      "J. R. R. Tolkien - The Hobbit English retail-EPUB3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-EPUB2-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-EPUBv3-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-EPUBv2-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ScannedPDF-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ePubDRM-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-TruePDF-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ScannedCBZ-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBZDigital-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBZ2024-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBZRetail-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-RetailCBZ-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBZRip-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ScannedCBR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBRScans-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-ScansCBR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBRScansOCR-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBRFullScan-xpost.zip",
      "J. R. R. Tolkien - The Hobbit English retail-CBRC2C300dpi-xpost.zip"
    ].each_with_index do |ebook_only_title, idx|
      audio_book = Book.create!(title: "The Hobbit", author: "J. R. R. Tolkien", book_type: :audiobook)
      audio_req = Request.create!(book: audio_book, user: @user, status: :searching, language: "en")
      ebook_row = audio_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: ebook_only_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:audioebook#{idx}",
        confidence_score: 95,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 50, "health" => 100, "auto_select_allowed" => false }
      )
      m4b_row = audio_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "J. R. R. Tolkien - The Hobbit English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:audiom4b#{idx}",
        confidence_score: 91,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, audio_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, ebook_row.reload.score_breakdown["auto_select_allowed"], ebook_only_title
      assert m4b_row.reload.selected?, ebook_only_title
    end
    SettingsService.set(:audiobook_approved_formats, [])

    [ [ :ebook, "EPUB" ], [ :audiobook, "M4B" ] ].each do |btype, fmt|
      %w[
        Trilogy Duology TrilogyPack CompleteSaga BookPack ThreeBookSet TwoBookSet BookSet3
        FullSeriesPack MultiBookPack Novels1to3 Quadrilogy SeriesComplete
        CompletePack FullPack FullSet CollectedSet CompleteBox FullBox Novels1and2 RetailThreeBookSet
        Retail3Books SetOfThree Novels1and2and3 ThreeInOne TwoBooksInOne ThreeNovelsInOne NovelsOneAndTwo
      ].each_with_index do |col_label, idx|
        col_book = Book.create!(title: "The Hunger Games", author: "Suzanne Collins", series: "The Hunger Games", series_position: "1", book_type: btype)
        col_req = Request.create!(book: col_book, user: @user, status: :searching, language: "en")
        col_row = col_req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Suzanne Collins - The Hunger Games English #{fmt}-#{col_label}-xpost.zip",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 100,
          magnet_url: "magnet:?xt=urn:btih:colbad#{btype}#{idx}",
          confidence_score: 100,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
        )
        single_row = col_req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Suzanne Collins - The Hunger Games English #{fmt}",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 25,
          magnet_url: "magnet:?xt=urn:btih:colgood#{btype}#{idx}",
          confidence_score: 99,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
        )
        assert_enqueued_with(job: DownloadJob) do
          assert_equal :selected_next, col_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
        end
        assert_equal false, col_row.reload.score_breakdown["auto_select_allowed"], "#{btype} #{col_label}"
        assert single_row.reload.selected?, "#{btype} #{col_label}"
      end
    end

    SettingsService.set(:audiobook_approved_formats, [ "m4b" ])
    [
      "Suzanne Collins - The Hunger Games English M4B-NODE-xpost.cbz",
      "Suzanne Collins - The Hunger Games English M4B-NODE-xpost.cbr",
      "Suzanne Collins - The Hunger Games English M4B-NODE-xpost.epub",
      "Suzanne Collins - The Hunger Games English M4B-NODE-xpost.pdf",
      "Suzanne Collins - The Hunger Games English M4B [CBZ]-xpost.zip",
      "Suzanne Collins - The Hunger Games English M4B CBZ-NODE-xpost.zip",
      "Suzanne Collins - The Hunger Games English M4B-NODE-xpost [EPUB].zip",
      "Suzanne Collins - The Hunger Games English M4B [PDF] (75th Anniversary Edition)",
      "Suzanne Collins - The Hunger Games English M4B (75th Anniversary Edition) [128].cbr",
      "Suzanne Collins - The Hunger Games English M4B (75th Anniversary Edition) 128.cbr"
    ].each_with_index do |bad_title, idx|
      ext_book = Book.create!(title: "The Hunger Games", author: "Suzanne Collins", series: "The Hunger Games", series_position: "1", book_type: :audiobook)
      ext_req = Request.create!(book: ext_book, user: @user, status: :searching, language: "en")
      bad_row = ext_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:extbad#{idx}",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
      )
      good_row = ext_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Suzanne Collins - The Hunger Games English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:extgood#{idx}",
        confidence_score: 99,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, ext_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, bad_row.reload.score_breakdown["auto_select_allowed"], bad_title
      assert good_row.reload.selected?, bad_title
    end
    [
      "Suzanne Collins - The Hunger Games English M4B.CBR.128kbps.m4b",
      "Suzanne Collins - The Hunger Games English M4B.128kbps.CBR.m4b",
      "Suzanne Collins - The Hunger Games English M4B.CBR.128.m4b",
      "Suzanne Collins - The Hunger Games English M4B.CBR.24kbps.m4b",
      "Suzanne Collins - The Hunger Games English M4B.24kbps.CBR.m4b",
      "Suzanne Collins - The Hunger Games English M4B.CBR.40kbps.m4b",
      "Suzanne Collins - The Hunger Games English M4B.40kbps.CBR.m4b",
      "Suzanne Collins - The Hunger Games English M4B.128kbps.CBR-NODE",
      "Suzanne Collins - The Hunger Games English M4B.128kbps.CBR-NODE.zip"
    ].each_with_index do |good_cbr_title, idx|
      cbr_book = Book.create!(title: "The Hunger Games", author: "Suzanne Collins", series: "The Hunger Games", series_position: "1", book_type: :audiobook)
      cbr_req = Request.create!(book: cbr_book, user: @user, status: :searching, language: "en")
      cbr_row = cbr_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: good_cbr_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:cbrgood#{idx}",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, cbr_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal true, cbr_row.reload.score_breakdown["auto_select_allowed"], good_cbr_title
      assert cbr_row.selected?, good_cbr_title
    end
    SettingsService.set(:audiobook_approved_formats, [])

    [ [ :ebook, "EPUB" ], [ :audiobook, "M4B" ] ].each do |btype, fmt|
      %w[#2 02].each_with_index do |bad_pos, idx|
        pos_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: btype)
        pos_req = Request.create!(book: pos_book, user: @user, status: :searching, language: "en")
        bad_pos_row = pos_req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Terry Pratchett - [#{bad_pos}] - The Colour of Magic English #{fmt}-NODE-xpost.zip",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 100,
          magnet_url: "magnet:?xt=urn:btih:preposbad#{btype}#{idx}",
          confidence_score: 100,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
        )
        good_pos_row = pos_req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Terry Pratchett - The Colour of Magic English #{fmt}",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 25,
          magnet_url: "magnet:?xt=urn:btih:preposgood#{btype}#{idx}",
          confidence_score: 99,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
        )
        assert_enqueued_with(job: DownloadJob) do
          assert_equal :selected_next, pos_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
        end
        assert_equal false, bad_pos_row.reload.score_breakdown["auto_select_allowed"], "#{btype} #{bad_pos}"
        assert good_pos_row.reload.selected?, "#{btype} #{bad_pos}"
      end
    end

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
    ].each_with_index do |comic_title, idx|
      comic_book = Book.create!(title: "Watchmen", author: "Alan Moore", book_type: :comicbook)
      comic_req = Request.create!(book: comic_book, user: @user, status: :searching, language: "en")
      comic_row = comic_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: comic_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:watchmencomic#{idx}",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, comic_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal true, comic_row.reload.score_breakdown["auto_select_allowed"], comic_title
      assert comic_row.selected?, comic_title
    end
  end

  test "selects Usenet file-indexed releases with matching recorded series tags while rejecting conflicting positions" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    [ [ :ebook, "EPUB" ], [ :audiobook, "M4B" ] ].each do |btype, fmt|
      [
        "[2/3] - \"Terry Pratchett - [Discworld 01] - The Colour of Magic English #{fmt}\"",
        "[1/3] - \"Terry Pratchett - The Colour of Magic (Discworld 01) English #{fmt}\""
      ].each_with_index do |indexed_title, idx|
        book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: btype)
        req = Request.create!(book: book, user: @user, status: :searching, language: "en")
        indexed_row = req.search_results.create!(
          guid: SecureRandom.uuid,
          title: indexed_title,
          indexer: "TestIndexer",
          status: :pending,
          seeders: 100,
          magnet_url: "magnet:?xt=urn:btih:usenetseriesok#{btype}#{idx}",
          confidence_score: 100,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => true }
        )
        plain_row = req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Terry Pratchett - The Colour of Magic English #{fmt}",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 25,
          magnet_url: "magnet:?xt=urn:btih:usenetseriesplain#{btype}#{idx}",
          confidence_score: 99,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
        )
        assert_enqueued_with(job: DownloadJob) do
          assert_equal :selected_next, req.send(:attempt_next_candidate!, failure_reason: "tracker error")
        end
        assert_equal true, indexed_row.reload.score_breakdown["auto_select_allowed"], "#{btype} #{indexed_title}"
        assert indexed_row.selected?, "#{btype} #{indexed_title}"
        refute plain_row.reload.selected?, "#{btype} #{indexed_title}"
      end

      bad_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: btype)
      bad_req = Request.create!(book: bad_book, user: @user, status: :searching, language: "en")
      bad_row = bad_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "[2/3] - \"Terry Pratchett - [Discworld 02] - The Colour of Magic English #{fmt}\"",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:usenetseriesbad#{btype}",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
      )
      good_row = bad_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English #{fmt}",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:usenetseriesgood#{btype}",
        confidence_score: 99,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, bad_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, bad_row.reload.score_breakdown["auto_select_allowed"], "#{btype} contradictory series"
      assert good_row.reload.selected?, "#{btype} contradictory series"
    end
  end

  test "rejects repeated-unit and plus-list compact collection labels during auto-select and fallback" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    [ [ :ebook, "EPUB" ], [ :audiobook, "M4B" ] ].each do |btype, fmt|
      %w[
        Book1andBook2 BookOneAndBookTwo Vol1andVol2 Books1Plus2
        BookIandBookII VolIandVolII PartIandPartII Bk1AndBk2
        BkII PtII BkIIIllustrated BkIIofIII
        Book2Part1 Vol2Part1 Vol1Vol2
        Book2EN Vol2EN Ch01Pt01 Ch1Ch2 Ch1Part1 Ch2Pt1 Book2PartA Book2PartB
        Book2PartAandB Ch1PtAandB Ch01a Ch01b Part1A Part1B
        BookIIEN BkIIEN
        Book2Illustrated Book2Revised RevisedBook2 IllustratedVol2 ExpandedBook2
        Discworld02 DiscworldBkII DiscworldBkIandBkII DiscworldBk2Pt1
        DiscworldChapter1 DiscworldTrack1 DiscworldEpisode1 DiscworldCh1of5
        Discworld0002 DiscworldBk0002 Discworld0002English
        Discworld01to02Reissue Discworld01to02OCR Discworld01to02NewEdition
        Discworld01of02Reissue Discworld01of02OCR
        Discworld01PartAReissue Discworld01PtBReissue Discworld01DiscAReissue
        Discworld01Ch01a Discworld01Part1A
        DiscworldIIEN DiscworldTwoEN
        DiscworldBkV DiscworldBkX DiscworldBkVEnglish
        DiscworldIIReissue DiscworldIIOCR DiscworldIINewEdition DiscworldII1stEdition DiscworldTwoReissue
        Discworld02Disk1 Discworld02File1
        DiscworldT02 DiscworldLivre02 DiscworldBand02 DiscworldTeil02
        Discworld02FirstEdition Discworld02SecondEdition Discworld02UKEdition
        Discworld02EN DiscworldIIv2 DiscworldBkIIv2 DiscworldTwov2
        Discworld02v2 Discworld02Rev2 Discworld02HQ Discworld02English Discworld02Unabr
        RetailDiscworld02
      ].each_with_index do |col_label, idx|
        book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: btype)
        req = Request.create!(book: book, user: @user, status: :searching, language: "en")
        bad_row = req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Terry Pratchett - The Colour of Magic English #{fmt}-#{col_label}-xpost.zip",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 100,
          magnet_url: "magnet:?xt=urn:btih:repcolbad#{btype}#{idx}",
          confidence_score: 100,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
        )
        good_row = req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Terry Pratchett - The Colour of Magic English #{fmt}",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 25,
          magnet_url: "magnet:?xt=urn:btih:repcolgood#{btype}#{idx}",
          confidence_score: 99,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
        )
        assert_enqueued_with(job: DownloadJob) do
          assert_equal :selected_next, req.send(:attempt_next_candidate!, failure_reason: "tracker error")
        end
        assert_equal false, bad_row.reload.score_breakdown["auto_select_allowed"], "#{btype} #{col_label}"
        assert good_row.reload.selected?, "#{btype} #{col_label}"
      end
    end
    %w[
      Discworld02MP3128kbps Discworld02MP364kbps
      Discworld0264kbps Discworld0296kbps
      Discworld02EN128kbps Discworld02MP320kbps Discworld02FLAC24bit96kHz
    ].each_with_index do |audio_bad, idx|
      book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
      req = Request.create!(book: book, user: @user, status: :searching, language: "en")
      bad_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B-#{audio_bad}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:mp3bad#{idx}",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
      )
      good_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:mp3good#{idx}",
        confidence_score: 99,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, bad_row.reload.score_breakdown["auto_select_allowed"], audio_bad
      assert good_row.reload.selected?, audio_bad
    end

    %w[Discworld0164kbps Discworld0196kbps].each_with_index do |audio_ok, idx|
      book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
      req = Request.create!(book: book, user: @user, status: :searching, language: "en")
      ok_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B-#{audio_ok}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:okbr#{idx}",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => true }
      )
      plain_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:okbrplain#{idx}",
        confidence_score: 99,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal true, ok_row.reload.score_breakdown["auto_select_allowed"], audio_ok
      assert ok_row.selected?, audio_ok
      refute plain_row.reload.selected?, audio_ok
    end

    [ [ :ebook, "EPUB" ], [ :audiobook, "M4B" ] ].each do |btype, fmt|
      no_pos_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: nil, book_type: btype)
      no_pos_req = Request.create!(book: no_pos_book, user: @user, status: :searching, language: "en")
      contra_row = no_pos_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English #{fmt}-Discworld02-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:noposbad#{btype}",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
      )
      consistent_row = no_pos_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English #{fmt}-Discworld01-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:noposgood#{btype}",
        confidence_score: 99,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, no_pos_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, contra_row.reload.score_breakdown["auto_select_allowed"], "#{btype} contradictory compact+bracket"
      assert_equal true, consistent_row.reload.score_breakdown["auto_select_allowed"], "#{btype} consistent compact+bracket"
      assert consistent_row.selected?, "#{btype} consistent compact+bracket"

      prov_payload = { "series" => { "name" => "Discworld" } }
      [ nil, "1" ].each do |pos_val|
        prov_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: nil, series_position: pos_val, book_type: btype)
        prov_req = Request.create!(book: prov_book, user: @user, status: :searching, language: "en")
        prov_bad = prov_req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English #{fmt}-Discworld02-xpost.zip",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 100,
          magnet_url: "magnet:?xt=urn:btih:provbad#{btype}#{pos_val}",
          confidence_score: 100,
          detected_language: "en",
          provider_payload: prov_payload,
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
        )
        prov_good = prov_req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English #{fmt}-Discworld01-xpost.zip",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 25,
          magnet_url: "magnet:?xt=urn:btih:provgood#{btype}#{pos_val}",
          confidence_score: 99,
          detected_language: "en",
          provider_payload: prov_payload,
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
        )
        assert_enqueued_with(job: DownloadJob) do
          assert_equal :selected_next, prov_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
        end
        assert_equal false, prov_bad.reload.score_breakdown["auto_select_allowed"], "provider #{btype} pos=#{pos_val}"
        assert_equal true, prov_good.reload.score_breakdown["auto_select_allowed"], "provider #{btype} pos=#{pos_val}"
        assert prov_good.selected?, "provider #{btype} pos=#{pos_val}"
      end
    end

    fjall_book = Book.create!(title: "The Ice Princess", author: "Camilla Läckberg", series: "Fjällbacka", series_position: "1", book_type: :ebook)
    fjall_req = Request.create!(book: fjall_book, user: @user, status: :searching, language: "en")
    fjall_bad = fjall_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Camilla Läckberg - The Ice Princess English EPUB-Fjallbacka02-xpost.zip",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:fjallbad",
      confidence_score: 100,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
    )
    fjall_good = fjall_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Camilla Läckberg - The Ice Princess English EPUB-Fjallbacka01-xpost.zip",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:fjallgood",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
    )
    assert_enqueued_with(job: DownloadJob) do
      assert_equal :selected_next, fjall_req.send(:attempt_next_candidate!, failure_reason: "tracker error")
    end
    assert_equal false, fjall_bad.reload.score_breakdown["auto_select_allowed"]
    assert_equal true, fjall_good.reload.score_breakdown["auto_select_allowed"]
    assert fjall_good.selected?
  end

  test "rejects resolution-qualified CBR comics and selects mixed-separator CBR audio during auto-select and fallback" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:audiobook_approved_formats, [ "m4b" ])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    %w[CBR300dpi CBR600dpi CBRFullColor300dpi CBRScan1920px CBRScanJPEG CBR1920px].each_with_index do |comic_label, idx|
      book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
      req = Request.create!(book: book, user: @user, status: :searching, language: "en")
      bad_comic = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English retail-#{comic_label}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:dpiAudioBad#{idx}",
        confidence_score: 95,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 50, "health" => 100, "auto_select_allowed" => false }
      )
      good_audio = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:dpiAudioGood#{idx}",
        confidence_score: 91,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "search_penalty" => 8, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal false, bad_comic.reload.score_breakdown["auto_select_allowed"], comic_label
      assert_equal 91, good_audio.reload.confidence_score, comic_label
      assert good_audio.selected?, comic_label
    end

    [
      "Terry Pratchett - The Colour of Magic English M4B.CBR 128kbps.m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR-128kbps.m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR_64kbps.m4b",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR [Unabridged].m4b",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR.Unabridged",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR-[Unabridged].m4b",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR-(Unabridged).m4b",
      "Terry Pratchett - The Colour of Magic English M4B [128kbps].CBR.m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR [128].m4b",
      "Terry Pratchett - The Colour of Magic English M4B.CBR-(128).m4b",
      "Terry Pratchett - The Colour of Magic English M4B [128kbps.CBR].m4b",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR_Unabridged",
      "Terry Pratchett - The Colour of Magic English M4B.128kbps.CBR Retail"
    ].each_with_index do |valid_cbr_title, idx|
      book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
      req = Request.create!(book: book, user: @user, status: :searching, language: "en")
      cbr_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: valid_cbr_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:mixedCbrGood#{idx}",
        confidence_score: 100,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => true }
      )
      plain_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:mixedCbrPlain#{idx}",
        confidence_score: 99,
        detected_language: "en",
        score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
      )
      assert_enqueued_with(job: DownloadJob) do
        assert_equal :selected_next, req.send(:attempt_next_candidate!, failure_reason: "tracker error")
      end
      assert_equal true, cbr_row.reload.score_breakdown["auto_select_allowed"], valid_cbr_title
      assert cbr_row.selected?, valid_cbr_title
      refute plain_row.reload.selected?, valid_cbr_title
    end
    SettingsService.set(:audiobook_approved_formats, [])
  end

  test "selects revised and expanded edition notes during auto-select and upgrade fallback" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    [ [ :ebook, "EPUB" ], [ :audiobook, "M4B" ] ].each do |btype, fmt|
      [
        "(Revised and Expanded Edition)",
        "(Revised & Expanded Edition)",
        "(Revised and Expanded)",
        "(First Edition)",
        "(2nd Revised, Updated, and Expanded Edition)"
      ].each_with_index do |note, idx|
        book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: btype)
        req = Request.create!(book: book, user: @user, status: :searching, language: "en")
        ed_row = req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Terry Pratchett - The Colour of Magic English #{note} #{fmt}",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 100,
          magnet_url: "magnet:?xt=urn:btih:revexp#{btype}#{idx}",
          confidence_score: 100,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 100, "auto_select_allowed" => false }
        )
        plain_row = req.search_results.create!(
          guid: SecureRandom.uuid,
          title: "Terry Pratchett - The Colour of Magic English #{fmt}",
          indexer: "TestIndexer",
          status: :pending,
          seeders: 25,
          magnet_url: "magnet:?xt=urn:btih:revexpplain#{btype}#{idx}",
          confidence_score: 99,
          detected_language: "en",
          score_breakdown: { "title" => 100, "author" => 100, "language" => 100, "format" => 100, "health" => 90, "auto_select_allowed" => true }
        )
        assert_enqueued_with(job: DownloadJob) do
          assert_equal :selected_next, req.send(:attempt_next_candidate!, failure_reason: "tracker error")
        end
        assert_equal true, ed_row.reload.score_breakdown["auto_select_allowed"], "#{btype} #{note}"
        assert ed_row.selected?, "#{btype} #{note}"
        refute plain_row.reload.selected?, "#{btype} #{note}"
      end
    end
  end

  test "blocks compact roman qualifier, v-prefix, unit-reissue, named subdivision, bitrate-lang, and explicit large-roman conflicts in auto-select" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])

    discworld1 = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    %w[
      DiscworldIIenglish DiscworldIIREISSUE DiscworldV02
      DiscworldV01toV02 DiscworldV01andV02 DiscworldV01toV02Retail Discworld01toV02
      Discworld01RetailPart2 Discworld01ENtoV02 DiscworldVol022024English Discworld022024Retail
      Discworld01ENGLISHPART2 Discworld01ENGLISHTOV02 Discworld01FRENCHPART2 Discworld01DELUXEPART2
      Discworld01FRandV02 Discworld01ITandV02 Discworld01FRAND02 Discworld01ITAND02
      Discworld01FrAndV02 Discworld01frandV02 Discworld01itAND02 Discworld01frPart2
      Discworld01FrEditionPart2 Discworld01frEditionToV02 Discworld01FrAACPart2 Discworld01ItAnniversaryPart2
      Discworld01frv2Part2 Discworld01frv2ToV02 Discworld01frrev2Part2 Discworld01frhqPart2
      Discworld01r2Part2 Discworld01R2ToV02 Discworld1stEdition01To02 Discworld01Retail1of3
      Discworld01FrRetailPart2 Discworld01Fr2024Part2
      DiscworldIIen DiscworldTwoen DiscworldIIenRetail DiscworldTwoenRetail DiscworldIIfr2024
      DiscworldIIenhq DiscworldTwoenuk
      DiscworldIIEN2024toV03 DiscworldIVRETAILPART2
      DiscworldIV2024Retail DiscworldII2024EN DiscworldIIpart2Retail DiscworldIIpartTwoReissue
      DiscworldBkIIReissue DiscworldBkTwoReissue
      Discworld01PartTwoReissue Discworld01ChIIReissue
    ].each_with_index do |bad_label, idx|
      req = Request.create!(book: discworld1, user: @user, status: :searching, language: "en")
      bad_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English EPUB-#{bad_label}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:dwbad#{idx}"
      )
      good_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English EPUB",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:dwgood#{idx}"
      )
      bad_row.calculate_score!
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req)
        assert selection.success?, bad_label
        assert_equal good_row, selection.search_result, bad_label
      end
    end

    discworld1_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :audiobook)
    %w[
      Discworld02128kbpsEN Discworld02128kEN Discworld02128kFR
      Discworld02128kfr Discworld02128ken Discworld02128kfrRetail DiscworldII128kfr
      DiscworldII128kbg DiscworldII128kbgRetail DiscworldII2024fr DiscworldIIMP3fr DiscworldIIM4Bfr
      Discworld128kfr2024Part2 Discworld128kfr2024ToV02 Discworld128kbpsfr2024Part2 Discworld128kbpsfr2024ToV02
      Discworld128ken2024Part2 Discworld128kde2024ToV02
      Discworld1411ken2024Part2 Discworld1536kde2024ToV02 Discworld3072kbpsen02
      Discworld01Part264kbps Discworld01Vol264kbps Discworld2024Part296kbps
      Discworld01Part216bit Discworld01Vol224bit Discworld01Part216bit44100Hz Discworld01Part224bit96kHz
      Discworld0244100Hz Discworld01Part0244100Hz Discworld0244100Hzen2024 Discworld0144100Hzen2024Part2
      Discworld2024Part02128k Discworld2024Vol02128k Discworld01RetailBook02128k Discworld01Part02128kfr
      Discworld01To02128kbpsMP3fr Discworld01To02128kbpsfr Discworld2024To02128kbps
      Discworld01r2128kPart2 Discworld01R2128kToV02 Discworld012024128kPart2 Discworld012024128kToV02
      Discworld01128kfrPart2 Discworld01128kfrToV02 Discworld01128kitPart2
      Discworld01r2Part2 Discworld01R2ToV02
      Discworld02384kbpsEN Discworld02512kbps DiscworldVol02384kbps
      Discworld01128kbpsPart2 Discworld01128kbpsTo02 Discworld01DiscAandBReissue
      Discworld01EN1536kPart2 Discworld01EN1411kToV02 Discworld011536kPart2 Discworld011411kTo02
      Discworld01EN384k2024Part2 Discworld01EN128k2024ToV02 Discworld01EN1411k2024Part2 Discworld01128k2024ToV02
      Discworld01en384kPart2 Discworld01en128 Discworld02en384k
      DiscworldIIen384k DiscworldTwoen384k DiscworldIIde1411k DiscworldTwode128k
      DiscworldIIenm4b DiscworldTwoenmp3
      DiscworldIIEN1536kbpsPart2
      Discworld216bit44100Hz Discworld224bit96kHz Discworld264kbps Discworld244kHz
      Discworld01Part244kHz Discworld01Vol288kHz Discworld01Disc244kHz
      Discworld1stEdition02 DiscworldFirstEdition02 DiscworldRetail02 Discworld2ndEdition02
      Discworld2ndCollectorsEdition02 Discworld2ndRevisedAndUpdated02 Discworld1stedvol02 Discworld1stedbook02
      Discworld2024Edition02 Discworld2024Retail02 Discworld128kbps02 Discworld44kHz02 Discworld24bit96kHz02
      Discworld2ndAnniversayEdition02 Discworld2ndAnniversary02 Discworld128kbps022024 Discworld128kbps20241stEd02
      Discworld202424bit96kHz64kbps02 DiscworldENFLAC02 DiscworldENM4B02 DiscworldENMP302 DiscworldENRETAIL02
      DiscworldITAAC02 DiscworldDEUNABRIDGED02 DiscworldenFLAC02 ENDiscworld02 RetailENDiscworld02 ENRetailDiscworld02
      DiscworldPTVol02 DiscworldPTBook02 DiscworldPTRetail02 DiscworldDutch02 DiscworldDutchCh01 DiscworldFRII DiscworldFRTWO
      DiscworldPTSpecial02 DiscworldPTStereo02 DiscworldVFII DiscworldVFIIRETAIL DiscworldDEFINITIVE02 DiscworldSIXTHEDITION02
      DiscworldBOOKTWONEWEDITION DiscworldTWONEWEDITION DiscworldTWOBOOKS DiscworldVFII1stEdition DiscworldVFII2ndEdition
      DiscworldTwoTheLightFantastic DiscworldBOOKIINEWEDITION DiscworldVFIINEWEDITION
      DiscworldBOOKIIIEQUALRITES DiscworldBOOKIILARGEPRINT DiscworldIITHELIGHTFANTASTIC DiscworldSIXTHELIGHTFANTASTIC
      DiscworldIIILLUSTRATED DiscworldSIXTHEN02 BOOKVSOURCERY DiscworldBOOKVSOURCERY BOOKVLARGEPRINT BOOKILARGEPRINT DiscworldIVMORT DiscworldVIWYRDSISTERS
      DiscworldFRIITHELIGHTFANTASTIC DiscworldFRIIIEQUALRITES DiscworldFRIILARGEPRINT DiscworldVIETNAMESE02
      Discworld01TOIVMORT Discworld01ANDVIWYRDSISTERS Discworld01TOIVLARGEPRINT
      Discworld01TOVSOURCERY Discworld01THRUVSOURCERY Discworld01ANDVFINAL Discworld01TOXMOVINGPICTURES
      Discworld01toivMort Discworld01tovSourcery Discworld01andiiTheLight discworld01toxxiJingo discworld01throughxxv
      Discworld01AndTheLightFantastic Discworld01AndWyrdSisters Discworld01AndMort Discworld01Andmort Discworld01PlusMort
      Discworld01WithMort Discworld01WithWyrdSisters Discworld01WithOtherStories Discworld01With02
      Discworld01WithBookOfStories Discworld01AndBookOfShadows Discworld01WithBookWyrdSisters
      DiscworldVolIvMort DiscworldVolIiTheLightFantastic Discworld01ToIvMort DiscworldIvMort DiscworldIiTheLightFantastic DiscworldivMort DiscworldiiTheLightFantastic
      DiscworldivMORT DiscworldiiTHELIGHTFANTASTIC DiscworldvSOURCERY
      DiscworldIVmort DiscworldIIthelightfantastic DiscworldxxiJingo DiscworldxxiJINGO Discworldtwothelightfantastic Discworldfourmort
      discworld01tovsourcery discworld01throughvsourcery discworld01toxmovingpictures
      discworld01tofourmort discworld01throughfivesourcery discworld01totwothelight
      discworldbookfourmort discworldvolfourmort discworldbookfivesourcery
      booksixwyrdsisters volsixwyrdsisters bookfourmort volfourmort bookvsourcery bookxmovingpictures
      chapteroneintroduction chapteronethebeginning
      AndOtherStories andotherstories ANDOTHERSTORIES Discworld01OtherStories
      AndOtherBooks AndOtherNovellas AndMoreTales AndMoreNovels Discworld01OtherBooks
      discworldvandotherstories discworldvandmort DiscworldvAndMort Dune1WITHILLUSTRATIONSANDMORT
      DiscworldiAndOtherStories discworldiandmort
      discworldvolvsourcery discworldbookvsourcery discworldbookxmovingpictures
      discworldvoliiTheLightFantastic discworldvoliithelightfantastic discworldbookivmort DiscworldVoliiTheLightFantastic
      BOOKVFINAL BOOKVIEric DiscworldBOOKVFINAL DiscworldBOOKVIENGLISH
      RETAILBOOKVSOURCERY RETAILBOOKIILARGEPRINT DISCWORLDBOOKVSOURCERY DISCWORLDBOOKIIIEQUALRITES
      DISCWORLDBKVSOURCERY DISCWORLDTOMOIILARGEPRINT DISCWORLDVOLVSOURCERY DISCWORLDVOLIVMORT DISCWORLDVOLVIWYRDSISTERS
      BookIINewEdition PartIINewEdition BookTwoTheLightFantastic
      Discworld01Part2320kHz Discworld01Part2999kHz Discworld01Part299kbps Discworld01Part2123kbps
    ].each_with_index do |bad_audio, idx|
      req = Request.create!(book: discworld1_audio, user: @user, status: :searching, language: "en")
      bad_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_audio}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:dwabad#{idx}"
      )
      good_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:dwagood#{idx}"
      )
      bad_row.calculate_score!
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req)
        assert selection.success?, bad_audio
        assert_equal good_row, selection.search_result, bad_audio
      end
    end

    %w[
      Discworld0164kbpsRetail Discworld0196kbpsv2 Discworld128kbpsEN Discworld128kbpsRetail
      Discworld448kbpsEN Discworld448kbpsRetail Discworld01128kEN Discworld128kEN
      Discworld01EN128k Discworld01EN128kRetail Discworld01EN128kretail Discworld01EN128kunabridged
      Discworld01EN128kenglish Discworld01EN128kproper
      Discworld01EN384k Discworld01EN384kretail Discworld01EN448k Discworld01EN512k
      Discworld01EN384k2024 Discworld01en384k Discworld01En512K Discworld01en128khq
      Discworld01EN1411k Discworld01EN1536k Discworld01EN2304k Discworld01EN128khq Discworld01EN128khd
      Discworld01EN448kbps Discworld01EN448kbpsRetail Discworld01EN2304kbps Discworld01EN3072kbpsRetail
      Discworld128kfr Discworld128kfr2024 Discworld128ken2024 Discworld128kde2024
      Discworld1411ken2024 Discworld1536kde2024 Discworld2304ken2024Retail Discworld3072kbpsen2024
      Discworld0144100Hzen2024 Discworld0148000Hzde2024 Discworld011411ken2024 Discworld01128kde2024
      Discworld0144100Hz Discworld44100Hz Discworld01r2128k Discworld012024128k
      Discworld16bit44100Hz Discworld24bit96kHz Discworld116bit44100Hz Discworld124bit96kHz
      Discworld44kHz Discworld88kHz Discworld01FLAC24bit96kHz
      DiscworldFirstEdition01 Discworld2ndEdition01 DiscworldRetail01 Discworld1stEdition01
      Discworld2ndCollectorsEdition01 Discworld2ndEdVol01 Discworld2024Edition01 Discworld128kbps01 Discworld24bit96kHz01
      Discworld2ndAnniversayEdition01 Discworld2ndAnniversary01 Discworld128kbps012024 Discworld128kbps20241stEd01
      Discworld202424bit96kHz64kbps01 Discworld202424bit96kHz64kbps DiscworldENFLAC01 DiscworldENRETAIL01
      DiscworldITAAC01 DiscworldDEUNABRIDGED01 DiscworldenFLAC01 ENDiscworld01 RetailENDiscworld01 ENDGAME
      DiscworldPTVol01 DiscworldDutch01 DiscworldCollectors01 DiscworldAudiobooks01 DiscworldEditions01 DiscworldFRI DiscworldFRONE
      DiscworldPTSpecial01 DiscworldPTStereo01 DiscworldVFI DiscworldDEFINITIVE01 DiscworldSIXTHEDITION01
      DiscworldIILLUSTRATED DiscworldIITALIAN DiscworldSIXTHEN01
      DiscworldFRIVOLOUS DiscworldDEVICE DiscworldENVIED DiscworldTOXIC DiscworldVIETNAMESE01 DiscworldVIE01 RETAILFILED REVOLVER INVOLVED REVOLVING
      SCRAPBOOKING2024 INVOLVED2024 PROVOLONE2024 REVOLVERRETAIL
      Discworld01Retail Discworld01Illustrated Discworld01RevisedAndUpdated Discworld01AndIllustrated
      Discworld01WithIllustrations Discworld01WithIllustrationsEN Discworld01WithIllustrationsHQ
      Discworld01WITHILLUSTRATIONS Discworld01WITHILLUSTRATIONSEN
      BookVault bookvault mybookvault thebookvault retailbookvault MyBookVault TheBookVault BookVibe bookvibe BOOKVIBE
      AndIllustrated WithIllustrations booksixthedition bookfourthedition
      BookIllustrations bookillustrations bookishclub BookishClub
      MotherBookshop MotherBookshelf motherbookshop motherbookshelf MOTHERBOOKSHOP MOTHERBOOKSHELF
      Discworldvintageretail Discworldvikingpress Discworldiillustrated Discworldiillustrations
      Discworldxmasedition DiscworldXMASEDITION Discworldxrayenabled
      Discworld01Android Discworld01android Discworld01ANDROID
    ].each_with_index do |ok_audio, idx|
      req = Request.create!(book: discworld1_audio, user: @user, status: :searching, language: "en")
      ok_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B-#{ok_audio}",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:dwaok#{idx}"
      )
      plain_row = req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:dwaplain#{idx}"
      )
      ok_row.calculate_score!
      plain_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req)
        assert selection.success?, ok_audio
        assert_equal ok_row, selection.search_result, ok_audio
      end
    end

    goosebumps1 = Book.create!(title: "Welcome to Dead House", author: "R. L. Stine", series: "Goosebumps", series_position: "1", book_type: :ebook)
    req_gb = Request.create!(book: goosebumps1, user: @user, status: :searching, language: "en")
    bad_gb = req_gb.search_results.create!(
      guid: SecureRandom.uuid,
      title: "R. L. Stine - Welcome to Dead House English EPUB-GoosebumpsBkL-xpost.zip",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:gbbadl"
    )
    good_gb = req_gb.search_results.create!(
      guid: SecureRandom.uuid,
      title: "R. L. Stine - Welcome to Dead House English EPUB",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:gbgoodl"
    )
    bad_gb.calculate_score!
    good_gb.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(req_gb)
      assert selection.success?
      assert_equal good_gb, selection.search_result
    end

    noseries_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    req_noseries = Request.create!(book: noseries_audio, user: @user, status: :searching, language: "en")
    first_row = req_noseries.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Terry Pratchett - The Colour of Magic English M4B-Chapter128kEnglish-xpost.zip",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:noseriesch128"
    )
    second_row = req_noseries.search_results.create!(
      guid: SecureRandom.uuid,
      title: "Terry Pratchett - The Colour of Magic English M4B",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 25,
      magnet_url: "magnet:?xt=urn:btih:noseriesclean"
    )
    first_row.calculate_score!
    second_row.calculate_score!
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(req_noseries)
      assert selection.success?
      assert_equal second_row, selection.search_result
    end

    %w[
      DiscworldPart2of3 DiscworldVol2of3 Discworld01Part2 Discworld01To02
      MP3Discworld01To02 MP3Discworld1of3
      Camp3of4 Camp3To4 Swamp3of4
      BookIINewEdition PartIINewEdition BookTwoTheLightFantastic BOOKVSOURCERY BOOKVLARGEPRINT BOOKILARGEPRINT
      RETAILBOOKVSOURCERY RETAILBOOKIILARGEPRINT DISCWORLDBOOKVSOURCERY DISCWORLDBOOKIIIEQUALRITES DISCWORLDVOLIIIEQUALRITES
      Discworld01TOIVMORT Discworld01ANDVIWYRDSISTERS Discworld01TOIVLARGEPRINT
      Discworld01TOVSOURCERY Discworld01THRUVSOURCERY Discworld01ANDVFINAL Discworld01TOXMOVINGPICTURES
      Discworld01toivMort Discworld01tovSourcery Discworld01andiiTheLight discworld01toxxiJingo discworld01throughxxv
      Discworld01AndTheLightFantastic Discworld01AndWyrdSisters Discworld01AndMort Discworld01Andmort Discworld01PlusMort
      Discworld01WithMort Discworld01WithWyrdSisters Discworld01WithOtherStories Discworld01With02
      Discworld01WithBookOfStories Discworld01AndBookOfShadows Discworld01WithBookWyrdSisters
      DiscworldVolIvMort DiscworldVolIiTheLightFantastic Discworld01ToIvMort
      DiscworldiAndOtherStories discworldiandmort
      discworldvolvsourcery discworldbookvsourcery discworldbookxmovingpictures
      discworldvoliiTheLightFantastic discworldvoliithelightfantastic discworldbookivmort DiscworldVoliiTheLightFantastic
      BOOKVFINAL BOOKVIEric DiscworldBOOKVFINAL DiscworldBOOKVIENGLISH DISCWORLDBOOKVIENGLISH
      DISCWORLDBKVSOURCERY DISCWORLDTOMOIILARGEPRINT DISCWORLDVOLVSOURCERY DISCWORLDVOLIVMORT DISCWORLDVOLVIWYRDSISTERS
      DiscworldBKVSOURCERY DiscworldTOMOIILARGEPRINT DiscworldVOLVSOURCERY DiscworldVOLIVMORT DiscworldVOLVIWYRDSISTERS
      DISCWORLDVOL02THELIGHTFANTASTIC DISCWORLDBK02THELIGHTFANTASTIC DISCWORLDVOL2 DISCWORLDVOL02RETAIL DISCWORLDBK02 DISCWORLDVOLUME02 DISCWORLDTOMO2
      discworldvol02thelightfantastic discworldbk02thelightfantastic discworldvol02 discworldvolume02 discworldtomo02 Discworldvol02
      discworld01throughiv discworld01toii discworld01andv
      DiscworldIAndMort DiscworldOneAndMort DiscworldIAndII DiscworldIThroughIV DiscworldOneToFour
      DiscworldiAndOtherStories discworldiandmort discworldiandii discworlditoiv discworldithroughxxvi discworldonetotwentyone
      discworldvthroughvi discworldvthruvi discworldvthroughx discworldoneandotherstories discworldoneandmort
      discworld01tovsourcery discworld01throughvsourcery discworld01toxmovingpictures
      discworld01tofourmort discworld01throughfivesourcery discworld01totwothelight
      discworldbookfourmort discworldvolfourmort discworldbookfivesourcery
      booksixwyrdsisters volsixwyrdsisters bookfourmort volfourmort bookvsourcery bookxmovingpictures
      chapteroneintroduction chapteronethebeginning
      AndOtherStories andotherstories ANDOTHERSTORIES Discworld01OtherStories
      AndOtherBooks AndOtherNovellas AndMoreTales AndMoreNovels Discworld01OtherBooks
      discworldvandotherstories discworldvandmort DiscworldvAndMort Dune1WITHILLUSTRATIONSANDMORT
      discworldvolvsourcery discworldbookvsourcery discworldbookxmovingpictures
      DiscworldVolIvMort DiscworldVolIiTheLightFantastic Discworld01ToIvMort
      Discworld01WithBookOfStories Discworld01AndBookOfShadows
      discworldvoliiTheLightFantastic discworldvoliithelightfantastic discworldbookivmort
      Discworld01Part244kHz Discworld01Vol288kHz Discworld01Disc244kHz
      Discworld01Part2320kHz Discworld01Part2999kHz Discworld01Vol2999kHz Discworld01Disc2999kHz
      Discworld01Part299kbps Discworld01Part2123kbps
    ].each_with_index do |bad_ns, idx|
      req_ns = Request.create!(book: noseries_audio, user: @user, status: :searching, language: "en")
      bad_ns_row = req_ns.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_ns}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:noseriesbad#{idx}"
      )
      good_ns_row = req_ns.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:noseriesgood#{idx}"
      )
      bad_ns_row.calculate_score!
      good_ns_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_ns)
        assert selection.success?, bad_ns
        assert_equal good_ns_row, selection.search_result, bad_ns
      end
    end

    provider_payload = { "series" => { "name" => "Discworld" } }
    %w[
      Discworld202424bit96kHz64kbps02 DiscworldENFLAC02 DiscworldENM4B02 DiscworldENMP302 DiscworldENRETAIL02
      DiscworldITAAC02 DiscworldDEUNABRIDGED02 DiscworldenFLAC02 ENDiscworld02 RetailENDiscworld02
      DiscworldPTVol02 DiscworldPTBook02 DiscworldPTRetail02 DiscworldFRII DiscworldFRTWO
      DiscworldPTSpecial02 DiscworldPTStereo02 DiscworldVFII DiscworldVFIIRETAIL DiscworldDEFINITIVE02 DiscworldSIXTHEDITION02
      DiscworldBOOKTWONEWEDITION DiscworldTWONEWEDITION DiscworldTWOBOOKS DiscworldVFII1stEdition DiscworldVFII2ndEdition
      DiscworldTwoTheLightFantastic DiscworldBOOKIINEWEDITION DiscworldVFIINEWEDITION
      DiscworldBOOKIIIEQUALRITES DiscworldBOOKIILARGEPRINT DiscworldIITHELIGHTFANTASTIC DiscworldSIXTHELIGHTFANTASTIC
      DiscworldIIILLUSTRATED DiscworldSIXTHEN02 BOOKVSOURCERY DiscworldBOOKVSOURCERY DiscworldIVMORT DiscworldVIWYRDSISTERS
      DiscworldFRIITHELIGHTFANTASTIC DiscworldFRIIIEQUALRITES DiscworldFRIILARGEPRINT
      Discworld01TOIVMORT Discworld01ANDVIWYRDSISTERS Discworld01TOIVLARGEPRINT
      Discworld01TOVSOURCERY Discworld01THRUVSOURCERY Discworld01ANDVFINAL Discworld01TOXMOVINGPICTURES
      Discworld01toivMort Discworld01tovSourcery Discworld01andiiTheLight discworld01toxxiJingo discworld01throughxxv
      Discworld01AndTheLightFantastic Discworld01AndWyrdSisters Discworld01AndMort Discworld01Andmort Discworld01PlusMort
      Discworld01WithMort Discworld01WithWyrdSisters Discworld01WithOtherStories Discworld01With02
      Discworld01WithBookOfStories Discworld01AndBookOfShadows Discworld01WithBookWyrdSisters
      DiscworldVolIvMort DiscworldVolIiTheLightFantastic Discworld01ToIvMort DiscworldIvMort DiscworldIiTheLightFantastic DiscworldivMort DiscworldiiTheLightFantastic
      DiscworldivMORT DiscworldiiTHELIGHTFANTASTIC DiscworldvSOURCERY
      DiscworldIVmort DiscworldIIthelightfantastic DiscworldxxiJingo DiscworldxxiJINGO Discworldtwothelightfantastic Discworldfourmort
      discworld01tovsourcery discworld01throughvsourcery discworld01toxmovingpictures
      discworld01tofourmort discworld01throughfivesourcery discworld01totwothelight
      discworldbookfourmort discworldvolfourmort discworldbookfivesourcery
      booksixwyrdsisters volsixwyrdsisters bookfourmort volfourmort bookvsourcery bookxmovingpictures
      chapteroneintroduction chapteronethebeginning
      AndOtherStories andotherstories ANDOTHERSTORIES Discworld01OtherStories
      AndOtherBooks AndOtherNovellas AndMoreTales AndMoreNovels Discworld01OtherBooks
      discworldvandotherstories discworldvandmort DiscworldvAndMort Dune1WITHILLUSTRATIONSANDMORT
      DiscworldiAndOtherStories discworldiandmort
      discworldvolvsourcery discworldbookvsourcery discworldbookxmovingpictures
      discworldvoliiTheLightFantastic discworldvoliithelightfantastic discworldbookivmort DiscworldVoliiTheLightFantastic BOOKVFINAL BOOKVIEric DiscworldBOOKVFINAL
      RETAILBOOKVSOURCERY RETAILBOOKIILARGEPRINT DISCWORLDBOOKVSOURCERY DISCWORLDBOOKIIIEQUALRITES
      DISCWORLDBKVSOURCERY DISCWORLDTOMOIILARGEPRINT DISCWORLDVOLVSOURCERY DISCWORLDVOLIVMORT DISCWORLDVOLVIWYRDSISTERS
    ].each_with_index do |bad_prov, idx|
      req_prov = Request.create!(book: noseries_audio, user: @user, status: :searching, language: "en")
      bad_prov_row = req_prov.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English M4B-#{bad_prov}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:provbad#{idx}",
        provider_payload: provider_payload
      )
      good_prov_row = req_prov.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:provgood#{idx}"
      )
      bad_prov_row.update_columns(confidence_score: 100, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_prov_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_prov)
        assert selection.success?, bad_prov
        assert_equal good_prov_row, selection.search_result, bad_prov
      end
    end

    %w[
      Discworld202424bit96kHz64kbps01 DiscworldENFLAC01 DiscworldENRETAIL01
      DiscworldITAAC01 DiscworldDEUNABRIDGED01 DiscworldenFLAC01 ENDiscworld01
      DiscworldPTVol01 DiscworldDutch01 DiscworldCollectors01 DiscworldFRI DiscworldFRONE
      DiscworldPTSpecial01 DiscworldPTStereo01 DiscworldVFI DiscworldDEFINITIVE01 DiscworldSIXTHEDITION01
      DiscworldIILLUSTRATED DiscworldIITALIAN DiscworldSIXTHEN01
      DiscworldFRIVOLOUS DiscworldDEVICE DiscworldENVIED DiscworldTOXIC DiscworldVIETNAMESE01 DiscworldVIE01 RETAILFILED REVOLVER INVOLVED REVOLVING
      SCRAPBOOKING2024 INVOLVED2024 PROVOLONE2024 REVOLVERRETAIL
      Discworld01Retail Discworld01Illustrated Discworld01RevisedAndUpdated Discworld01AndIllustrated
      Discworld01WithIllustrations Discworld01WithIllustrationsEN Discworld01WithIllustrationsHQ
      Discworld01WITHILLUSTRATIONS Discworld01WITHILLUSTRATIONSEN
      BookVault bookvault mybookvault thebookvault retailbookvault MyBookVault TheBookVault BookVibe bookvibe BOOKVIBE
      AndIllustrated WithIllustrations booksixthedition bookfourthedition
      BookIllustrations bookillustrations bookishclub BookishClub
      MotherBookshop MotherBookshelf motherbookshop motherbookshelf MOTHERBOOKSHOP MOTHERBOOKSHELF
      Discworldvintageretail Discworldvikingpress Discworldiillustrated Discworldiillustrations
      Discworldxmasedition DiscworldXMASEDITION Discworldxrayenabled
      Discworld01Android Discworld01android Discworld01ANDROID
    ].each_with_index do |ok_prov, idx|
      req_prov = Request.create!(book: noseries_audio, user: @user, status: :searching, language: "en")
      ok_prov_row = req_prov.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - [Discworld 01] - The Colour of Magic English M4B-#{ok_prov}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:provok#{idx}",
        provider_payload: provider_payload
      )
      plain_prov_row = req_prov.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:provplain#{idx}"
      )
      ok_prov_row.update_columns(confidence_score: 100, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      plain_prov_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_prov)
        assert selection.success?, ok_prov
        assert_equal ok_prov_row, selection.search_result, ok_prov
      end
    end

    discworld6_audio = Book.create!(title: "Wyrd Sisters", author: "Terry Pratchett", series: "Discworld", series_position: "6", book_type: :audiobook)
    %w[DiscworldVIETNAMESE02 DiscworldVIE02 DiscworldVIETNAMESE01 DiscworldVolsIX DiscworldVolsIXRetail DiscworldBooksIXIllustrated DiscworldVolumesIX].each_with_index do |bad_dw6, idx|
      req_dw6 = Request.create!(book: discworld6_audio, user: @user, status: :searching, language: "en")
      bad_dw6_row = req_dw6.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - Wyrd Sisters English M4B-#{bad_dw6}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:dw6bad#{idx}"
      )
      bad_dw6_row.update_columns(confidence_score: 100, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      selection = AutoSelectService.call(req_dw6)
      assert_not selection.success?, bad_dw6
    end
    %w[DiscworldBookVIEnglish DiscworldBOOKVIENGLISH DiscworldBookVIEdition DiscworldVolSix discworldvolsix discworldbooksix].each_with_index do |ok_dw6, idx|
      req_dw6_ok = Request.create!(book: discworld6_audio, user: @user, status: :searching, language: "en")
      ok_dw6_row = req_dw6_ok.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - Wyrd Sisters English M4B-#{ok_dw6}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:dw6ok#{idx}"
      )
      ok_dw6_row.update_columns(confidence_score: 100, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_dw6_ok)
        assert selection.success?, ok_dw6
        assert_equal ok_dw6_row, selection.search_result, ok_dw6
      end
    end

    %w[
      DiscworldBook2 DiscworldVolII DiscworldVolV DiscworldVol999 DiscworldIvMort DiscworldIiTheLightFantastic
      DiscworldivMort DiscworldiiTheLightFantastic Discworldivmort Discworldiithelightfantastic Discworldxxijingo
      Discworldvsourcery DiscworldXMOVINGPICTURES DiscworldVolVIKingdomCome DiscworldVolXLargePrint DiscworldVsourcery DiscworldVolVsourcery DiscworldXmovingpictures
      DiscworldVolVIKINGDOMCOME Discworldvolvikingdomcome Discworld01TheLightFantastic DiscworldITheLightFantastic Discworld01Mort
      chapteriithejourney chapterivthejourney chapteriiithebeginning
      AndTwoBooks AndTwoNovels AndTwoStories AndTwoNovellas TwoNovellas ThreeNovellas Discworld01TwoNovellas
      andtwoshortstories ANDTWOSHORTSTORIES AndTwelveNovellas Discworld01TwelveNovellas
      andtwomoreshortstories ANDTWOMORESHORTSTORIES andtwoshortstoriesincluded AndOneNovella SetOfTwelve PackOfTwelve
      AndNewStories AndTwoUnpublishedNovellas AndUnpublishedLetters And1Novella AndOneMoreNovella PlusANovella
      AdditionalStories AdditionalNovellas AnotherNovella AnotherStory
      AndTwoLostNovellas AndTwoRareNovellas AndTwoOriginalNovellas AndThreeLostStories PlusNovellas
      discworldbookfourmort discworldbookfivesourcery
    ].each_with_index do |bad_po, idx|
      req_po = Request.create!(book: noseries_audio, user: @user, status: :searching, language: "en")
      bad_po_row = req_po.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B-#{bad_po}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:pobad#{idx}",
        provider_payload: provider_payload
      )
      good_po_row = req_po.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:pogood#{idx}"
      )
      bad_po_row.update_columns(confidence_score: 100, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_po_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_po)
        assert selection.success?, bad_po
        assert_equal good_po_row, selection.search_result, bad_po
      end
    end

    discworld20_ebook = Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :ebook)
    %w[DiscworldXXIjingo DiscworldXXIJINGO DiscworldXXIJingo DiscworldxxijingoRetail DiscworldXXIJINGORetail].each_with_index do |bad_dw20, idx|
      req_dw20 = Request.create!(book: discworld20_ebook, user: @user, status: :searching, language: "en")
      bad_row = req_dw20.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - Hogfather English EPUB-#{bad_dw20}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:dw20bad#{idx}"
      )
      good_row = req_dw20.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - Hogfather English EPUB",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:dw20good#{idx}"
      )
      bad_row.update_columns(confidence_score: 100, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_dw20)
        assert selection.success?, bad_dw20
        assert_equal good_row, selection.search_result, bad_dw20
      end
    end

    noseries_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    [
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby and Two Novellas) English EPUB",
      "Terry Pratchett - The Colour of Magic (Illustrated by Josh Kirby, Other Novellas) English EPUB",
      "Terry Pratchett - The Colour of Magic Illustrated by Josh Kirby and Other Novellas English EPUB",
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
    ].each_with_index do |bad_illus_title, idx|
      req_ic = Request.create!(book: noseries_ebook, user: @user, status: :searching, language: "en")
      bad_row = req_ic.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_illus_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:icbad#{idx}"
      )
      good_row = req_ic.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English EPUB",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:icgood#{idx}"
      )
      bad_row.update_columns(confidence_score: 100, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_ic)
        assert selection.success?, bad_illus_title
        assert_equal good_row, selection.search_result, bad_illus_title
      end
    end

    [
      "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Two More Novellas Included) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Two Novellas) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Unpublished Novellas) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and New Stories) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and One Novella) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and New Poetry) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and New Fiction) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Equal Rites) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and A Memoir) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and A Diary) English M4B",
      "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and A Journal) English M4B"
    ].each_with_index do |bad_narr_title, idx|
      req_nc = Request.create!(book: noseries_audio, user: @user, status: :searching, language: "en")
      bad_row = req_nc.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_narr_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:ncbad#{idx}"
      )
      good_row = req_nc.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:ncgood#{idx}"
      )
      bad_row.update_columns(confidence_score: 100, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_nc)
        assert selection.success?, bad_narr_title
        assert_equal good_row, selection.search_result, bad_narr_title
      end
    end

    discworld18_ebook = Book.create!(title: "Maskerade", author: "Terry Pratchett", series: "Discworld", series_position: "18", book_type: :ebook)
    %w[DiscworldXVIIInterestingTimes Discworldxviiinterestingtimes].each_with_index do |bad_dw18, idx|
      req_dw18 = Request.create!(book: discworld18_ebook, user: @user, status: :searching, language: "en")
      bad_row = req_dw18.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - Maskerade English EPUB-#{bad_dw18}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:dw18bad#{idx}"
      )
      good_row = req_dw18.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - Maskerade English EPUB",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:dw18good#{idx}"
      )
      bad_row.update_columns(confidence_score: 100, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_dw18)
        assert selection.success?, bad_dw18
        assert_equal good_row, selection.search_result, bad_dw18
      end
    end

    discworld2_ebook = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :ebook)
    %w[
      Discworld02VikingBook04
      Discworld02VintageBook3
      Discworld02VikingBooks04
      Discworldipad04Mort
      DiscworldIPAD04MORT
      Discworldicloud04Mort
      Discworldimprint04Mort
      DiscworldVikingPress04Mort
    ].each_with_index do |bad_dw2, idx|
      req_dw2 = Request.create!(book: discworld2_ebook, user: @user, status: :searching, language: "en")
      bad_row = req_dw2.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Light Fantastic English EPUB-#{bad_dw2}-xpost.zip",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:dw2pubbad#{idx}"
      )
      good_row = req_dw2.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Light Fantastic English EPUB",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:dw2pubgood#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_dw2)
        assert selection.success?, bad_dw2
        assert_equal good_row, selection.search_result, bad_dw2
      end
    end

    two_narr_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer, Stephen Briggs", book_type: :audiobook)
    grrm_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "George R. R. Martin", book_type: :audiobook)
    plain_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :audiobook)
    plain_ebook = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", book_type: :ebook)
    [
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B", nil ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Equal Rites) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B", { "narrators" => [ "Nigel Planer", "Stephen Briggs" ] } ],
      [ grrm_book, "Terry Pratchett - The Colour of Magic (Read by George R.R. Martin and Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B", nil ],
      [ grrm_book, "Terry Pratchett - The Colour of Magic (Read by George R. R. Martin and Mort) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B", nil ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-PlusNovellaIncluded-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B", nil ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-AndTwoUnseenStoriesIncluded-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B", nil ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-NewStoriesIncluded-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B", nil ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods and Terry Pratchett) English EPUB", "Terry Pratchett - The Colour of Magic English EPUB", nil ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods, Terry Pratchett, 75th Anniversary Edition) English EPUB", "Terry Pratchett - The Colour of Magic English EPUB", nil ]
    ].each_with_index do |(book_item, bad_title, clean_title, payload), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        provider_payload: payload,
        magnet_url: "magnet:?xt=urn:btih:rev9bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev9good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    democracy = Book.create!(title: "Democracy in America", author: "Alexis de Tocqueville", series: "Classics", series_position: "1", book_type: :ebook)
    socratic = Book.create!(title: "The Socratic Method", author: "Ward Farnsworth", series: "Classics", series_position: "1", book_type: :ebook)
    [
      [ democracy, "Alexis de Tocqueville - Democracy in America English EPUB-Classics01DemocracyInAmerica-xpost.zip", "Alexis de Tocqueville - Democracy in America English EPUB" ],
      [ socratic, "Ward Farnsworth - The Socratic Method English EPUB-Classics01TheSocraticMethod-xpost.zip", "Ward Farnsworth - The Socratic Method English EPUB" ]
    ].each_with_index do |(book_item, ok_title, plain_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:ocrok#{idx}"
      )
      plain_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: plain_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:ocrplain#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      plain_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    np1_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Nigel Planer", book_type: :audiobook)
    pos1_noseries = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series_position: "1", book_type: :ebook)
    [
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVikingPublishers04Mort-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldViking04Mort-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ np1_book, "Terry Pratchett - The Colour of Magic English M4B-NODE (Read by Nigel Planer and Small Gods)", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ np1_book, "Terry Pratchett - The Colour of Magic English M4B-xpost [Narrated by Nigel Planer and Equal Rites]", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel.Planer.and.Small.Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer-and-Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods, and Terry Pratchett) English EPUB", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic (Illustrated by Small Gods; Terry Pratchett) English EPUB", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-PlusASecondNovel-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-WithAnUnseenStory-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic English EPUB-Discworld04Mort-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ pos1_noseries, "Terry Pratchett - The Colour of Magic English EPUB-Discworld04Mort-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev10bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev10good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    [
      [ np1_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Jim Dale) English M4B-NODE (2024)" ],
      [ np1_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Jim Dale) English M4B-NODE [2024]" ],
      [ np1_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer and Jim Dale) English M4B-NODE 128 kbps" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-NODE 1 file" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-NODE 1file" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-NODE 1-file" ]
    ].each_with_index do |(book_item, ok_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev11ok#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    [
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.et.Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic Illustrated by Small Gods - Terry Pratchett English EPUB", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-andafinalstory-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVikingIVMort-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldPenguin04Retail-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic English EPUB-Otherworld01Bitten-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic English EPUB-Discworld0004Mort-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic English EPUB-DiscworldIVMort-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev11bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev11good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    [
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-NODE 1 file [ZIP]" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-NODE 1 file (2024) 128 kbps" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-NODE 1 file 128 kbps (2024)" ]
    ].each_with_index do |(book_item, ok_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev12ok#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    [
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldSummary02-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldWorkbook02-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldAbridged02Retail-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldDover04Retail-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldTor4-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldPenguinIVMort-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldRandomHouseIV-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic English EPUB-GracelingRealmIIIBitterblue-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic English EPUB-DiscworldIVUpInArms-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-Andafinalstory-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic Illustrated by Small Gods - T. Pratchett English EPUB", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer plus Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev12bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev12good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    utf8_req = Request.create!(book: plain_audio, user: @user, status: :searching, language: "en")
    utf8_clean = nil
    utf8_emdash = nil
    ActiveRecord::Base.transaction do
      utf8_clean = utf8_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:utf8clean"
      )
      utf8_clean.calculate_score!
      utf8_emdash = utf8_req.search_results.create!(
        guid: SecureRandom.uuid,
        title: "Terry Pratchett - The Colour of Magic English M4B \u2014128 kbps",
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:utf8emdash"
      )
      utf8_emdash.calculate_score!
    end
    assert_equal 2, utf8_req.search_results.count
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(utf8_req)
      assert selection.success?
      assert_equal utf8_emdash, selection.search_result
    end

    hamlet_book = Book.create!(title: "Hamlet", author: "William Shakespeare", book_type: :audiobook)
    hamlet_req = Request.create!(book: hamlet_book, user: @user, status: :searching, language: "en")
    hamlet_row = hamlet_req.search_results.create!(
      guid: SecureRandom.uuid,
      title: "William Shakespeare - Hamlet English M4B-NODE 1 file (1603)",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:hamlet1603"
    )
    hamlet_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(hamlet_req)
      assert selection.success?
      assert_equal hamlet_row, selection.search_result
    end

    [
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-discworldsample02-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldPenguinIV2024-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldPenguinV-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIVMort-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldDK04Retail-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic English EPUB-WheelOfTimeVIIACrownOfSwords-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic Illustrated by Small Gods - T. Pratchett | English EPUB", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer.with.Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer featuring Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-AndASecondVolume-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev13bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev13good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    [
      "Terry Pratchett - The Colour of Magic English M4B 1 file fran\u00E7ais",
      "Terry Pratchett - The Colour of Magic English M4B 1 file \u2014CDs",
      "Terry Pratchett - The Colour of Magic English M4B 1 file \u2014US",
      "Terry Pratchett - The Colour of Magic English M4B 1 file \u2014ES (2024)"
    ].each_with_index do |utf8_end_title, idx|
      sj_req = Request.create!(book: plain_audio, user: @user, status: :pending, language: "en")
      job = SearchJob.new
      generation = job.send(:claim_search!, sj_req)
      clean_res = {
        source: SearchResult::SOURCE_PROWLARR,
        result: IndexerClients::Result.new(
          guid: "utf8-s-clean-#{idx}",
          title: "Terry Pratchett - The Colour of Magic English M4B",
          indexer: "TestIndexer",
          size_bytes: 1.megabyte,
          seeders: 25,
          leechers: 0,
          download_url: "https://downloads.example/utf8-s-clean-#{idx}",
          magnet_url: "magnet:?xt=urn:btih:utf8sclean#{idx}",
          info_url: "https://indexer.example/utf8-s-clean-#{idx}",
          published_at: Time.current
        )
      }
      utf8_res = {
        source: SearchResult::SOURCE_PROWLARR,
        result: IndexerClients::Result.new(
          guid: "utf8-s-end-#{idx}",
          title: utf8_end_title,
          indexer: "TestIndexer",
          size_bytes: 1.megabyte,
          seeders: 100,
          leechers: 0,
          download_url: "https://downloads.example/utf8-s-end-#{idx}",
          magnet_url: "magnet:?xt=urn:btih:utf8send#{idx}",
          info_url: "https://indexer.example/utf8-s-end-#{idx}",
          published_at: Time.current
        )
      }
      assert_enqueued_with(job: DownloadJob) do
        assert job.send(:complete_search, sj_req, generation, results: [ clean_res, utf8_res ], store_offers: [], indexer_error: nil), utf8_end_title
      end
      assert_equal 2, sj_req.search_results.count, utf8_end_title
    end

    [
      "William Shakespeare - Hamlet English M4B-NODE 1 file (\u0661\u0666\u0660\u0663)",
      "William Shakespeare - Hamlet English M4B-NODE 1 file (\u0662\u0660\u0662\u0664)",
      "William Shakespeare - Hamlet English M4B-NODE 1 file \u0661\u0662\u0668 kbps",
      "William Shakespeare - Hamlet English M4B-NODE 1 file 128#{' ' * 89}kbps"
    ].each_with_index do |ok_hamlet_title, idx|
      req_item = Request.create!(book: hamlet_book, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_hamlet_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:hamletuni#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_hamlet_title
        assert_equal ok_row, selection.search_result, ok_hamlet_title
      end
    end

    hp_book = Book.create!(title: "Harry Potter", author: "Joanne Kathleen Rowling", book_type: :ebook)
    [
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-Discworld2024Penguin04-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-Discworld2024PenguinIV-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVSourcery-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldDKV-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-discworldsampleii-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ hp_book, "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - JK Rowling English EPUB", "Joanne Kathleen Rowling - Harry Potter English EPUB" ],
      [ hp_book, "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - JKRowling English EPUB", "Joanne Kathleen Rowling - Harry Potter English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic English EPUB-DiscworldVSourcery-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ plain_ebook, "Terry Pratchett - The Colour of Magic English EPUB-DiscworldXLRaisingSteam-xpost.zip", "Terry Pratchett - The Colour of Magic English EPUB" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer ft. Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-AndAnotherWork-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev14bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev14good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    mort4_book = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :ebook)
    eric9_book = Book.create!(title: "Eric", author: "Terry Pratchett", series: "Discworld", series_position: "9", book_type: :ebook)
    hog20_book = Book.create!(title: "Hogfather", author: "Terry Pratchett", series: "Discworld", series_position: "20", book_type: :ebook)
    [
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCIV" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVMort" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldDKIVRetail" ],
      [ eric9_book, "Terry Pratchett - Eric English EPUB-DiscworldBBCIX" ],
      [ hog20_book, "Terry Pratchett - Hogfather English EPUB-DiscworldBBCXX" ]
    ].each_with_index do |(book_item, ok_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev15ok#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    got_book = Book.create!(title: "A Game of Thrones", author: "George Raymond Richard Martin", book_type: :ebook)
    sg_book = Book.create!(title: "Small Gods", author: "Terry Pratchett", book_type: :ebook)
    [
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldRetail2024Penguin04-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldEN2024BBCV-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldRetail2024sampleii-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCITheColourOfMagic-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ hp_book, "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - J.KRowling English EPUB", "Joanne Kathleen Rowling - Harry Potter English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - G. RR Martin English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ sg_book, "Terry Pratchett - Small Gods English EPUB-DiscworldITheColourOfMagic-xpost.zip", "Terry Pratchett - Small Gods English EPUB" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer reads Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer mit Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic English M4B-AndAnotherWriting-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev15bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev15good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    com1_book = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", series: "Discworld", series_position: "1", book_type: :ebook)
    [
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVEPUB-xpost.zip" ],
      [ com1_book, "Terry Pratchett - The Colour of Magic English EPUB-DiscworldBBCI-xpost.zip" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldEN2024RetailBBCII-xpost.zip" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones Illustrated by John Howe - (2024) English EPUB" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer com Stephen Briggs) English M4B-NODE-xpost.zip" ]
    ].each_with_index do |(book_item, ok_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev16ok#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    [
      [ hp_book, "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - \"JK Rowling\" English EPUB", "Joanne Kathleen Rowling - Harry Potter English EPUB" ],
      [ hp_book, "Joanne Kathleen Rowling - Harry Potter Illustrated by Fantastic Beasts - (JK Rowling) English EPUB", "Joanne Kathleen Rowling - Harry Potter English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - (George Raymond Richard Martin) English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - [GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: Nigel.Planer.reads.Small.Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Read by Nigel Planer com Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIVEPUB-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCI-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIEN-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldEN2024RetailBBCIVMort-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ sg_book, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIVMort-xpost.zip", "Terry Pratchett - Small Gods English EPUB" ],
      [ sg_book, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCITheColourOfMagic-xpost.zip", "Terry Pratchett - Small Gods English EPUB" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev16bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev16good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    wok_audio = Book.create!(title: "The Way of Kings", author: "Brandon Sanderson", book_type: :audiobook)
    [
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by Kate Reading) English M4B" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVePub-xpost.zip" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVMORT-xpost.zip" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIIePub-xpost.zip" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldEN2024RETAILBBCII-xpost.zip" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by John Howe] English EPUB" ]
    ].each_with_index do |(book_item, ok_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev17ok#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    [
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIVEPub-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIVEPUBRetail-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldEN2024RETAILBBCIVMort-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldRETAILBBCIV-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIVMORT-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ sg_book, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIVMORT-xpost.zip", "Terry Pratchett - Small Gods English EPUB" ],
      [ sg_book, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIIIEQUALRITES-xpost.zip", "Terry Pratchett - Small Gods English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] [GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones (Illustrated by Fevre Dream) - George Raymond Richard Martin English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream (by George Raymond Richard Martin) English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream (2024) - George Raymond Richard Martin English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - [retail] [GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - GRR Martin! English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer read Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer performed Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev17bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev17good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    er3_book = Book.create!(title: "Equal Rites", author: "Terry Pratchett", series: "Discworld", series_position: "3", book_type: :ebook)
    src5_book = Book.create!(title: "Sourcery", author: "Terry Pratchett", series: "Discworld", series_position: "5", book_type: :ebook)
    [
      [ mort4_book, "Terry Pratchett - Mort English FB2-DiscworldBBCIVFB2-xpost.zip" ],
      [ mort4_book, "Terry Pratchett - Mort English AZW3-DiscworldBBCIVAZW3-xpost.zip" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by Anthony Read Jr.) English M4B" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by Anthony Read III) English M4B" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIIILLUSTRATED-xpost.zip" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVMORT2024-xpost.zip" ],
      [ src5_book, "Terry Pratchett - Sourcery English EPUB-DiscworldBBCVSOURCERY-xpost.zip" ],
      [ src5_book, "Terry Pratchett - Sourcery English EPUB-DiscworldBBCV2024-xpost.zip" ]
    ].each_with_index do |(book_item, ok_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev18ok#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    [
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English FB2-DiscworldBBCIVFB2-xpost.zip", "Terry Pratchett - The Light Fantastic English FB2" ],
      [ er3_book, "Terry Pratchett - Equal Rites English AZW3-DiscworldBBCIVAZW3-xpost.zip", "Terry Pratchett - Equal Rites English AZW3" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCIIILLUSTRATED-xpost.zip", "Terry Pratchett - Mort English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVIILLUSTRATED-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCIVMORT2024-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ sg_book, "Terry Pratchett - Small Gods English EPUB-DiscworldBBCIVMORT2024-xpost.zip", "Terry Pratchett - Small Gods English EPUB" ],
      [ sg_book, "Terry Pratchett - Small Gods English EPUB-DiscworldIVMORT-xpost.zip", "Terry Pratchett - Small Gods English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVSOURCERY-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCV2024-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - by: GRR Martin English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones Illustrated by Fevre Dream - retail | GRR Martin English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones (Illustrated by Fevre Dream; retail; GRR Martin) English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - (2024) [English] [retail] [EPUB] [GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer voiced Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev18bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev18good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    lf2_audio = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :audiobook)
    mort4_audio = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :audiobook)
    lf2_comic = Book.create!(title: "The Light Fantastic", author: "Terry Pratchett", series: "Discworld", series_position: "2", book_type: :comicbook)
    mort4_comic = Book.create!(title: "Mort", author: "Terry Pratchett", series: "Discworld", series_position: "4", book_type: :comicbook)
    er3_audio = Book.create!(title: "Equal Rites", author: "Terry Pratchett", series: "Discworld", series_position: "3", book_type: :audiobook)
    hp2_ebook = Book.create!(title: "The Chamber of Secrets", author: "J. K. Rowling", series: "Harry Potter", series_position: "2", book_type: :ebook)
    [
      [ mort4_audio, "Terry Pratchett - Mort English M4B-DiscworldBBCIVM4B-xpost.zip" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVKF8-xpost.zip" ],
      [ mort4_comic, "Terry Pratchett - Mort English CBZ-DiscworldBBCIVCB7-xpost.zip" ],
      [ mort4_book, "Terry Pratchett - Mort English FB2-DiscworldBBCIVFB22024-xpost.zip" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer III) English M4B" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer Ph.D.) English M4B" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by Sung Kang) English M4B" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by Anthony Read Ph.D.) English M4B" ]
    ].each_with_index do |(book_item, ok_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev19ok#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    [
      [ lf2_audio, "Terry Pratchett - The Light Fantastic English M4B-DiscworldBBCIVM4B-xpost.zip", "Terry Pratchett - The Light Fantastic English M4B" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVKF8-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ lf2_comic, "Terry Pratchett - The Light Fantastic English CBZ-DiscworldBBCVCB7-xpost.zip", "Terry Pratchett - The Light Fantastic English CBZ" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English FB2-DiscworldBBCIVFB22024-xpost.zip", "Terry Pratchett - The Light Fantastic English FB2" ],
      [ er3_audio, "Terry Pratchett - Equal Rites English MP3-DiscworldBBCIVMP32024-xpost.zip", "Terry Pratchett - Equal Rites English MP3" ],
      [ sg_book, "Terry Pratchett - Small Gods English EPUB-DiscworldVSOURCERY-xpost.zip", "Terry Pratchett - Small Gods English EPUB" ],
      [ hp2_ebook, "J. K. Rowling - The Chamber of Secrets English EPUB-HarryPotterBBCVORDEROFPHOENIX-xpost.zip", "J. K. Rowling - The Chamber of Secrets English EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVERIC-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail; by GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [by:] [GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - by. [GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: N. Planer brings Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev19bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev19good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    sting_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Sting", book_type: :audiobook)
    rdn_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Robert De Niro, Stephen Briggs", book_type: :audiobook)
    [
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVERSOBOOKS" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVOYAGERBOOKS" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer III and Stephen Briggs) English M4B" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: Nigel Planer Ph.D. and Stephen Briggs M.D.) English M4B" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by Lee Sang-Min) English M4B" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by Min Jin Lee) English M4B" ]
    ].each_with_index do |(book_item, ok_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev20ok#{idx}"
      )
      ok_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => true })
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    [
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCIVCB72024-xpost.zip", "Terry Pratchett - Mort English EPUB" ],
      [ mort4_audio, "Terry Pratchett - Mort English M4B-DiscworldBBCIVKF8Retail-xpost.zip", "Terry Pratchett - Mort English M4B" ],
      [ mort4_comic, "Terry Pratchett - Mort English CBZ-DiscworldBBCIVMP32024-xpost.zip", "Terry Pratchett - Mort English CBZ" ],
      [ sting_audio, "Terry Pratchett - The Colour of Magic (Narrator: Sting sings Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ rdn_audio, "Terry Pratchett - The Colour of Magic (Narrator: R. De Niro brings Small Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ two_narr_book, "Terry Pratchett - The Colour of Magic (Narrator: N. Planer-Brings-Small-Gods) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldBBCVFEETOFCLAY-xpost.zip", "Terry Pratchett - The Light Fantastic English EPUB" ],
      [ sg_book, "Terry Pratchett - Small Gods English EPUB-DiscworldVFEETOFCLAY-xpost.zip", "Terry Pratchett - Small Gods English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail; by [GRR Martin]] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail\u2014by GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail + by GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev20bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev20good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    oconnell_audio = Book.create!(title: "The Colour of Magic", author: "Terry Pratchett", narrator: "Jack O'Connell, Stephen Briggs", book_type: :audiobook)
    [
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVERSOBOOKS02" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVOYAGERBOOKS02" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVersoBooks2024EPUB" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVIKINGPRESS2024" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by David Sung-Won Cho) English M4B" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by James Sang-Min Lee) English M4B" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by Lee Sang-hyun) English M4B" ],
      [ wok_audio, "Brandon Sanderson - The Way of Kings (Read by Park Sung-hoon) English M4B" ],
      [ discworld2_ebook, "Terry Pratchett - The Light Fantastic English EPUB-DiscworldVersoBooks2024" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-PenguinBooks2024" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldOpusPress2024" ]
    ].each_with_index do |(book_item, ok_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      ok_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: ok_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev21ok#{idx}"
      )
      ok_row.calculate_score!
      assert_equal true, ok_row.score_breakdown["auto_select_allowed"], ok_title
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, ok_title
        assert_equal ok_row, selection.search_result, ok_title
      end
    end

    [
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [#{'by-' * 4096}GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldIVRemasteredMP32024-xpost.zip", "Terry Pratchett - Mort English EPUB" ],
      [ mort4_audio, "Terry Pratchett - Mort English M4B-DiscworldBBCIVUnabrKF82024-xpost.zip", "Terry Pratchett - Mort English M4B" ],
      [ mort4_comic, "Terry Pratchett - Mort English CBZ-DiscworldBBC2024MP3Retail-xpost.zip", "Terry Pratchett - Mort English CBZ" ],
      [ oconnell_audio, "Terry Pratchett - The Colour of Magic (Narrator: J. O'Connell brings Mort) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ plain_audio, "Terry Pratchett - The Colour of Magic (Narrator: Cher sang Mort) English M4B-NODE-xpost.zip", "Terry Pratchett - The Colour of Magic English M4B" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail; by [GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - #{'[' * 9}by GRR Martin#{']' * 9} English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail by GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail by: GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail.by.GRR.Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev21bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev21good#{idx}"
      )
      bad_row.update_columns(confidence_score: 99, score_breakdown: { "title" => 100, "auto_select_allowed" => false })
      good_row.calculate_score!
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end

    smith_audio = Book.create!(title: "Mort", author: "Terry Pratchett", narrator: "Jane Smith-Jones", book_type: :audiobook)
    [
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldRemasteredMP304-xpost.epub", "Terry Pratchett - Mort English EPUB" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-RemasteredMP3Discworld04-xpost.epub", "Terry Pratchett - Mort English EPUB" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCFLAC04-xpost.epub", "Terry Pratchett - Mort English EPUB" ],
      [ mort4_book, "Terry Pratchett - Mort English EPUB-DiscworldBBCFLACIV-xpost.epub", "Terry Pratchett - Mort English EPUB" ],
      [ mort4_audio, "Terry Pratchett - Mort English M4B-DiscworldRemasteredEPUB04-xpost.m4b", "Terry Pratchett - Mort English M4B" ],
      [ mort4_audio, "Terry Pratchett - Mort English M4B-DiscworldBBCEPUBIV-xpost.m4b", "Terry Pratchett - Mort English M4B" ],
      [ smith_audio, "Terry Pratchett - Mort (Read by J.Smith-Jones Small Gods) English M4B", "Terry Pratchett - Mort English M4B" ],
      [ smith_audio, "Terry Pratchett - Mort (Read by J. Smith-Jones-Small-Gods) English M4B", "Terry Pratchett - Mort English M4B" ],
      [ smith_audio, "Terry Pratchett - Mort (Read by J. Smith-Jones.Small.Gods) English M4B", "Terry Pratchett - Mort English M4B" ],
      [ mort4_audio, "Terry Pratchett - Mort (Read by Nigel Planer Sang Small Gods) English M4B", "Terry Pratchett - Mort English M4B" ],
      [ mort4_audio, "Terry Pratchett - Mort (Read by Cher Stars Wyrd) English M4B", "Terry Pratchett - Mort English M4B" ],
      [ mort4_audio, "Terry Pratchett - Mort (Read by Nigel Planer-Sang-Wyrd) English M4B", "Terry Pratchett - Mort English M4B" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [Españolñ-by GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [Español-by GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail.EPUB.by.GRR.Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail.by.2024.by.GRR.Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ],
      [ got_book, "George Raymond Richard Martin - A Game of Thrones [Illustrated by Fevre Dream] - [retail by-GRR Martin] English EPUB", "George Raymond Richard Martin - A Game of Thrones English EPUB" ]
    ].each_with_index do |(book_item, bad_title, clean_title), idx|
      req_item = Request.create!(book: book_item, user: @user, status: :searching, language: "en")
      bad_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: bad_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 100,
        magnet_url: "magnet:?xt=urn:btih:rev22bad#{idx}"
      )
      good_row = req_item.search_results.create!(
        guid: SecureRandom.uuid,
        title: clean_title,
        indexer: "TestIndexer",
        status: :pending,
        seeders: 25,
        magnet_url: "magnet:?xt=urn:btih:rev22good#{idx}"
      )
      bad_row.calculate_score!
      good_row.calculate_score!
      assert_equal false, bad_row.score_breakdown["auto_select_allowed"], bad_title
      assert_enqueued_with(job: DownloadJob) do
        selection = AutoSelectService.call(req_item)
        assert selection.success?, bad_title
        assert_equal good_row, selection.search_result, bad_title
      end
    end
  end

  test "refreshes stale scores for MAM VIP tags and bracketed ebook LIT formats" do
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])

    audio_book = Book.create!(title: "The Example Book", author: "Jane Doe", book_type: :audiobook)
    audio_request = Request.create!(book: audio_book, user: @user, status: :searching, language: "en")
    stale_audio_guide = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book Study Guide by Jane Doe [ENG / M4B] [VIP]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalevipguide",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )
    stale_audio_exact = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book by Jane Doe [ENG / M4B] [VIP]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:stalevipexact",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_audio_vip_edition = audio_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book [VIP] Edition by Jane Doe [ENG / M4B]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalevipdedition",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(audio_request)
      assert selection.success?, selection.reason.to_s
      assert_equal stale_audio_exact, selection.search_result
    end
    assert_equal ReleaseScorer::SCORE_VERSION, stale_audio_exact.reload.score_breakdown["scorer_version"]
    assert_equal true, stale_audio_exact.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_audio_guide.reload.score_breakdown["scorer_version"]
    assert_equal false, stale_audio_guide.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_audio_vip_edition.reload.score_breakdown["scorer_version"]
    assert_equal false, stale_audio_vip_edition.score_breakdown["auto_select_allowed"]

    ebook_book = Book.create!(title: "The Example Book", author: "Jane Doe", book_type: :ebook)
    ebook_request = Request.create!(book: ebook_book, user: @user, status: :searching, language: "en")
    stale_ebook_negative = ebook_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book [English Lit / EPUB] by Jane Doe",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:staleebookenglishlit",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )
    stale_ebook_exact = ebook_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book by Jane Doe [ENG / EPUB LIT MOBI PDF]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:staleebooklit",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    stale_ebook_leading_lit = ebook_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book [LIT / EPUB] by Jane Doe [ENG / EPUB]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:staleebookleadinglit",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(ebook_request)
      assert selection.success?, selection.reason.to_s
      assert_equal stale_ebook_exact, selection.search_result
    end
    assert_equal ReleaseScorer::SCORE_VERSION, stale_ebook_negative.reload.score_breakdown["scorer_version"]
    assert_equal false, stale_ebook_negative.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_ebook_leading_lit.reload.score_breakdown["scorer_version"]
    assert_equal false, stale_ebook_leading_lit.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_ebook_exact.reload.score_breakdown["scorer_version"]
    assert_equal true, stale_ebook_exact.score_breakdown["auto_select_allowed"]

    lit_variant_request = Request.create!(book: ebook_book, user: @user, status: :searching, language: "en")
    stale_ebook_dot_lit = lit_variant_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book by Jane Doe [ENG / EPUB / .LIT / MOBI]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 30,
      magnet_url: "magnet:?xt=urn:btih:staleebookdotlit",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )
    stale_ebook_title_lit = lit_variant_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book by Jane Doe [ENG / EPUB / Lit / MOBI]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:staleebooktitlelit",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(lit_variant_request)
      assert selection.success?, selection.reason.to_s
      assert_equal stale_ebook_dot_lit, selection.search_result
    end
    assert_equal ReleaseScorer::SCORE_VERSION, stale_ebook_dot_lit.reload.score_breakdown["scorer_version"]
    assert_equal true, stale_ebook_dot_lit.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_ebook_title_lit.reload.score_breakdown["scorer_version"]
    assert_equal true, stale_ebook_title_lit.score_breakdown["auto_select_allowed"]

    vip_series_book = Book.create!(
      title: "The Example Book",
      author: "Jane Doe",
      book_type: :audiobook,
      series: "VIP",
      series_position: "1"
    )
    vip_series_request = Request.create!(book: vip_series_book, user: @user, status: :searching, language: "en")
    stale_vip_next = vip_series_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book by Jane Doe [VIP] 2 [ENG / M4B]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 100,
      magnet_url: "magnet:?xt=urn:btih:stalevipnext",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )
    stale_vip_exact = vip_series_request.search_results.create!(
      guid: SecureRandom.uuid,
      title: "The Example Book by Jane Doe [ENG / M4B] [VIP]",
      indexer: "TestIndexer",
      status: :pending,
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:stalevipexactseries",
      confidence_score: 99,
      detected_language: "en",
      score_breakdown: {
        "title" => 100,
        "author" => 100,
        "language" => 100,
        "format" => 100,
        "health" => 100,
        "auto_select_allowed" => false,
        "scorer_version" => 2,
        "file_size_adjustment" => 0,
        "file_size_status" => "unknown"
      }
    )

    assert_enqueued_with(job: DownloadJob) do
      selection = AutoSelectService.call(vip_series_request)
      assert selection.success?, selection.reason.to_s
      assert_equal stale_vip_exact, selection.search_result
    end
    assert_equal ReleaseScorer::SCORE_VERSION, stale_vip_next.reload.score_breakdown["scorer_version"]
    assert_equal false, stale_vip_next.score_breakdown["auto_select_allowed"]
    assert_equal ReleaseScorer::SCORE_VERSION, stale_vip_exact.reload.score_breakdown["scorer_version"]
    assert_equal true, stale_vip_exact.score_breakdown["auto_select_allowed"]
  end

  def sized_ebook_result(size_bytes:, magnet_url:, download_url: nil, seeders: 20)
    create_search_result(
      title: "The Pending Ebook - Another Author English EPUB",
      confidence_score: nil,
      detected_language: nil,
      size_bytes: size_bytes,
      seeders: seeders,
      magnet_url: magnet_url,
      download_url: download_url
    )
  end

  def create_search_result(attrs = {})
    result = @request.search_results.create!({
      guid: SecureRandom.uuid,
      title: "Test Result English Audiobook",
      indexer: "TestIndexer",
      status: :pending,
      confidence_score: 95,
      detected_language: "en"
    }.merge(attrs))
    result
  end
end
