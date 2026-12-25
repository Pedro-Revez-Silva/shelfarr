# frozen_string_literal: true

require "test_helper"

class RequestRetryTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @pending = requests(:pending_request)
    @not_found_waiting = requests(:not_found_waiting)
    @max_retries_exceeded = requests(:max_retries_exceeded)
  end

  test "processable returns pending requests ordered by created_at" do
    older_book = Book.create!(title: "Older Processable", book_type: :ebook, open_library_work_id: "OL_OLDER_P")
    newer_book = Book.create!(title: "Newer Processable", book_type: :ebook, open_library_work_id: "OL_NEWER_P")

    older_request = Request.create!(book: older_book, user: users(:one), status: :pending, created_at: 2.days.ago)
    newer_request = Request.create!(book: newer_book, user: users(:one), status: :pending, created_at: 1.day.ago)

    processable = Request.processable
    older_index = processable.find_index(older_request)
    newer_index = processable.find_index(newer_request)

    assert older_index < newer_index, "Older request should come before newer request"
  end

  test "with_issues returns attention_needed and failed requests" do
    issues = Request.with_issues

    assert_includes issues, requests(:failed_request)
    assert_includes issues, requests(:max_retries_exceeded)
    assert_not_includes issues, requests(:pending_request)
    assert_not_includes issues, requests(:not_found_waiting)
  end

  test "retry_due returns not_found requests with past next_retry_at" do
    retry_due = Request.retry_due

    assert_includes retry_due, requests(:not_found_retry_due)
    assert_not_includes retry_due, requests(:not_found_waiting)
    assert_not_includes retry_due, requests(:pending_request)
  end


  test "schedule_retry! sets not_found status with exponential backoff" do
    request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :searching,
      retry_count: 0
    )

    base_delay_hours = SettingsService.get(:retry_base_delay_hours)

    freeze_time do
      result = request.schedule_retry!

      assert result
      assert request.not_found?
      assert_equal 1, request.retry_count
      assert_in_delta Time.current + base_delay_hours.hours, request.next_retry_at, 1.second
    end
  end

  test "schedule_retry! doubles delay with each retry" do
    base_delay_hours = SettingsService.get(:retry_base_delay_hours)

    request1 = Request.create!(book: books(:ebook_pending), user: users(:one), status: :searching, retry_count: 0)
    freeze_time do
      request1.schedule_retry!
      assert_in_delta Time.current + base_delay_hours.hours, request1.next_retry_at, 1.second
    end

    request2 = Request.create!(book: books(:audiobook_acquired), user: users(:one), status: :searching, retry_count: 1)
    freeze_time do
      request2.schedule_retry!
      expected_delay = base_delay_hours * 2
      assert_in_delta Time.current + expected_delay.hours, request2.next_retry_at, 1.second
    end
  end

  test "schedule_retry! caps delay at max_delay_days" do
    base_delay_hours = SettingsService.get(:retry_base_delay_hours)
    max_delay_days = SettingsService.get(:retry_max_delay_days)
    max_delay_hours = max_delay_days * 24

    # Calculate retry_count that would exceed max_delay without exceeding max_retries
    # Formula: base_delay * 2^retry_count > max_delay_hours
    # With base=24 and max=168 (7 days), retry_count=3 gives 24*8=192 > 168
    request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :searching,
      retry_count: 3
    )

    freeze_time do
      request.schedule_retry!
      assert_in_delta Time.current + max_delay_hours.hours, request.next_retry_at, 1.second
    end
  end

  test "schedule_retry! flags attention when max_retries reached" do
    max_retries = SettingsService.get(:max_retries)

    request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :searching,
      retry_count: max_retries
    )

    result = request.schedule_retry!

    assert_not result
    assert request.attention_needed?
    assert_includes request.issue_description, "Maximum retry attempts"
  end


  test "requeue! moves not_found back to pending" do
    request = requests(:not_found_retry_due)
    assert request.not_found?
    previous_generation = request.search_generation

    request.requeue!

    assert request.pending?
    assert_nil request.next_retry_at
    assert_equal previous_generation + 1, request.search_generation
  end


  test "retry_now! resets request for immediate processing when no selected result" do
    request = @max_retries_exceeded
    assert request.attention_needed?
    previous_generation = request.search_generation

    request.retry_now!

    assert request.pending?
    assert_nil request.next_retry_at
    assert_not request.attention_needed?
    assert_nil request.issue_description
    assert_equal previous_generation + 1, request.search_generation
  end

  test "retry_now! clears stale store offers from an awaiting purchase request" do
    request = @pending
    request.update!(status: :awaiting_purchase)
    request.store_offers.create!(
      provider: "ebooks_com",
      external_id: "retry-stale-offer",
      title: request.book.title,
      market: "PT",
      formats: [ "epub" ],
      drm_free: true,
      storefront_url: "https://www.ebooks.com/en-pt/book/retry-stale-offer/"
    )

    request.retry_now!

    assert request.reload.pending?
    assert_empty request.store_offers.reload
  end

  test "mark_for_attention! creates a request event" do
    request = @pending

    assert_difference -> { request.request_events.count }, 1 do
      request.mark_for_attention!("Something broke")
    end

    event = request.request_events.recent.first
    assert_equal "attention_flagged", event.event_type
    assert_equal "Something broke", event.message
    assert_equal "request", event.source
  end

  test "mark_for_attention! sends attention notification" do
    request = @pending
    attention_requests = []

    NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
      request.mark_for_attention!("Something broke")
    end

    assert_equal [ request ], attention_requests
  end

  test "mark_for_attention! still marks request when outbound notification fails" do
    request = @pending

    OutboundNotifications::Dispatcher.stub :notify, ->(**) { raise "Webhook delivery failed" } do
      request.mark_for_attention!("Something broke")
    end

    request.reload
    assert request.attention_needed?
    assert_equal "Something broke", request.issue_description
  end

  test "schedule_retry! sends attention notification when max_retries reached" do
    max_retries = SettingsService.get(:max_retries)
    request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :searching,
      retry_count: max_retries
    )
    attention_requests = []

    NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
      result = request.schedule_retry!

      assert_not result
    end

    request.reload
    assert request.not_found?
    assert request.attention_needed?
    assert_equal max_retries + 1, request.retry_count
    assert_equal [ request ], attention_requests
  end

  test "retry_now! blocklists failed selected result and grabs next candidate" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(title: "Test Book", book_type: :ebook, open_library_work_id: "OL_RETRY_DL")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :downloading,
      attention_needed: true,
      issue_description: "Download failed"
    )

    search_result = request.search_results.create!(
      guid: "test-guid-retry",
      title: "Test Result",
      status: :selected,
      download_url: "http://example.com/test.nzb"
    )
    fallback_result = request.search_results.create!(
      guid: "test-guid-retry-next",
      title: "Test Result Next",
      status: :rejected,
      confidence_score: 95,
      detected_language: "en",
      download_url: "http://example.com/test-next.nzb"
    )

    request.downloads.create!(
      name: "Test Download",
      search_result: search_result,
      status: :failed
    )

    assert_difference -> { request.downloads.count }, 1 do
      assert_enqueued_with(job: DownloadJob) do
        request.retry_now!
      end
    end

    request.reload
    assert request.downloading?
    assert_not request.attention_needed?
    assert_nil request.issue_description

    assert search_result.reload.blocklisted?
    assert search_result.rejected?
    assert fallback_result.reload.selected?

    new_download = request.downloads.order(created_at: :desc).first
    assert new_download.queued?
    assert_equal fallback_result.title, new_download.name
  end

  test "retry_now! blocklists failed selected result and restarts search when auto-select is disabled" do
    SettingsService.set(:auto_select_enabled, false)
    book = Book.create!(title: "Test Book Retry Off", book_type: :ebook, open_library_work_id: "OL_RETRY_OFF")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :downloading,
      attention_needed: true,
      issue_description: "Download failed"
    )
    search_result = request.search_results.create!(
      guid: "test-guid-retry-off",
      title: "Test Result",
      status: :selected,
      download_url: "http://example.com/test.nzb"
    )
    request.downloads.create!(name: "Test Download", search_result: search_result, status: :failed)

    request.retry_now!

    assert request.reload.pending?
    assert search_result.reload.blocklisted?
    assert_not request.attention_needed?
  end

  test "retry_now! does not blocklist selected result because of an older unrelated failed download" do
    SettingsService.set(:auto_select_enabled, true)
    book = Book.create!(title: "Test Book Retry Stale", book_type: :ebook, open_library_work_id: "OL_RETRY_STALE")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :downloading,
      attention_needed: true,
      issue_description: "Old failure"
    )
    old_result = request.search_results.create!(
      guid: "test-guid-old-failed",
      title: "Old failed result",
      status: :rejected,
      download_url: "http://example.com/old.nzb"
    )
    selected_result = request.search_results.create!(
      guid: "test-guid-new-selected",
      title: "New selected result",
      status: :selected,
      download_url: "http://example.com/new.nzb"
    )
    request.downloads.create!(name: old_result.title, search_result: old_result, status: :failed)

    request.retry_now!

    assert request.reload.pending?
    assert_not selected_result.reload.blocklisted?
    assert_not old_result.reload.blocklisted?
  end

  test "retry_now! keeps replace_library_file when the same result failed configuration" do
    book = Book.create!(
      title: "Confirmed Replacement",
      book_type: :ebook,
      file_path: "/ebooks/confirmed-replacement.epub",
      open_library_work_id: "OL_RETRY_REPLACE"
    )
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :not_found,
      attention_needed: true,
      issue_description: "Download client configuration error"
    )
    selected = request.search_results.create!(
      guid: "retry-replace-same",
      title: "Confirmed Replacement",
      status: :selected,
      download_url: "http://example.com/confirmed.nzb"
    )
    failed = request.downloads.create!(
      name: selected.title,
      search_result: selected,
      status: :failed,
      configuration_failure: true,
      replace_library_file: true
    )

    assert_enqueued_with(job: DownloadJob) do
      request.retry_now!
    end

    retried = request.downloads.order(:id).last
    assert_not_equal failed.id, retried.id
    assert retried.queued?
    assert retried.replace_library_file?
    assert_equal selected.id, retried.search_result_id
    assert request.reload.downloading?
  end

  test "retry_now! keeps replace_library_file when auto-select falls back to another result" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    book = Book.create!(
      title: "Fallback Replacement",
      book_type: :ebook,
      file_path: "/ebooks/fallback-replacement.epub",
      open_library_work_id: "OL_RETRY_REPLACE_NEXT"
    )
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :downloading,
      attention_needed: true,
      issue_description: "Download failed"
    )
    selected = request.search_results.create!(
      guid: "retry-replace-failed",
      title: "Fallback Replacement",
      status: :selected,
      confidence_score: 95,
      detected_language: "en",
      download_url: "http://example.com/failed.nzb"
    )
    fallback = request.search_results.create!(
      guid: "retry-replace-next",
      title: "Fallback Replacement [EPUB]",
      status: :rejected,
      confidence_score: 95,
      detected_language: "en",
      download_url: "http://example.com/next.nzb"
    )
    request.downloads.create!(
      name: selected.title,
      search_result: selected,
      status: :failed,
      replace_library_file: true
    )

    assert_enqueued_with(job: DownloadJob) do
      request.retry_now!
    end

    assert selected.reload.blocklisted?
    assert fallback.reload.selected?
    retried = request.downloads.order(:id).last
    assert_equal fallback.id, retried.search_result_id
    assert retried.replace_library_file?
  end

  test "retry_now! does not mark a retry as a replacement when the failed download was not one" do
    SettingsService.set(:auto_select_enabled, false)
    book = Book.create!(
      title: "Ordinary Retry",
      book_type: :ebook,
      file_path: "/ebooks/ordinary-retry.epub",
      open_library_work_id: "OL_RETRY_NOT_REPLACE"
    )
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :not_found,
      attention_needed: true,
      issue_description: "Download client configuration error"
    )
    selected = request.search_results.create!(
      guid: "retry-not-replace",
      title: "Ordinary Retry",
      status: :selected,
      download_url: "http://example.com/ordinary.nzb"
    )
    request.downloads.create!(
      name: selected.title,
      search_result: selected,
      status: :failed,
      configuration_failure: true,
      replace_library_file: false
    )

    assert_enqueued_with(job: DownloadJob) do
      request.retry_now!
    end

    assert_not request.downloads.order(:id).last.replace_library_file?
  end

  test "retry after an exhausted replacement keeps consent when no result stays selected" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:preferred_download_types, %w[torrent usenet direct])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    book = Book.create!(
      title: "Confirmed Replacement Audiobook",
      author: "Test Author",
      book_type: :audiobook,
      file_path: "/audiobooks/Test Author/Confirmed Replacement Audiobook",
      open_library_work_id: "OL_RETRY_REPLACE_SEARCH"
    )
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :downloading,
      language: "en"
    )
    selected = request.search_results.create!(
      guid: "failed-replacement-torrent",
      title: "Confirmed Replacement Audiobook Test Author M4B",
      status: :selected,
      confidence_score: 95,
      detected_language: "en",
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:failedreplacementtorrent"
    )
    failed = request.downloads.create!(
      name: selected.title,
      search_result: selected,
      status: :downloading,
      replace_library_file: true
    )

    assert_equal :exhausted, request.handle_download_failure!(failed, reason: "Download failed in client")
    assert request.reload.not_found?
    assert_not request.search_results.selected.exists?
    assert failed.reload.replace_library_file?

    request.retry_now!
    assert request.pending?
    assert_not request.search_results.selected.exists?

    fresh = request.search_results.create!(
      guid: "fresh-replacement-torrent",
      title: "Confirmed Replacement Audiobook Test Author M4B",
      status: :pending,
      confidence_score: 95,
      detected_language: "en",
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:freshreplacementtorrent"
    )

    assert_enqueued_with(job: DownloadJob) do
      SearchJob.new.send(:attempt_auto_select, request)
    end

    chosen = request.downloads.order(:id).last
    assert_not_equal failed.id, chosen.id
    assert_equal fresh.id, chosen.search_result_id
    assert chosen.replace_library_file?
    assert request.reload.downloading?
  end

  test "retry after an exhausted ordinary failure does not become a library replacement" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:preferred_download_types, %w[torrent usenet direct])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    book = Book.create!(
      title: "Ordinary Exhausted Audiobook",
      author: "Test Author",
      book_type: :audiobook,
      file_path: "/audiobooks/Test Author/Ordinary Exhausted Audiobook",
      open_library_work_id: "OL_RETRY_ORDINARY_SEARCH"
    )
    request = Request.create!(book: book, user: users(:one), status: :downloading, language: "en")
    selected = request.search_results.create!(
      guid: "failed-ordinary-torrent",
      title: "Ordinary Exhausted Audiobook Test Author M4B",
      status: :selected,
      confidence_score: 95,
      detected_language: "en",
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:failedordinarytorrent"
    )
    request.downloads.create!(
      name: selected.title,
      search_result: selected,
      status: :downloading,
      replace_library_file: false
    )

    request.handle_download_failure!(request.downloads.sole, reason: "Download failed in client")
    request.retry_now!
    request.search_results.create!(
      guid: "fresh-ordinary-torrent",
      title: "Ordinary Exhausted Audiobook Test Author M4B",
      status: :pending,
      confidence_score: 95,
      detected_language: "en",
      seeders: 20,
      magnet_url: "magnet:?xt=urn:btih:freshordinarytorrent"
    )

    SearchJob.new.send(:attempt_auto_select, request)

    assert_not request.downloads.order(:id).last.replace_library_file?
  end

  test "retry_now! restarts search when there is a selected result but no failed download" do
    book = Book.create!(title: "Test Book 2", book_type: :ebook, open_library_work_id: "OL_RETRY_SEARCH")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :downloading,
      attention_needed: true,
      issue_description: "Something went wrong"
    )

    request.search_results.create!(
      guid: "test-guid-search",
      title: "Test Result",
      status: :selected,
      download_url: "http://example.com/test.nzb"
    )

    request.retry_now!

    request.reload
    assert request.pending?, "Should restart search when no failed download exists"
  end


  test "cancel! marks request as failed" do
    request = @pending

    request.cancel!

    assert request.failed?
    assert_not request.attention_needed?
    assert_nil request.issue_description
  end


  test "complete! clears attention_needed and issue_description" do
    request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :processing,
      attention_needed: true,
      issue_description: "Some issue that was resolved"
    )

    request.complete!

    assert request.completed?
    assert_not request.attention_needed?
    assert_nil request.issue_description
    assert request.completed_at.present?
  end


  test "select_result! clears attention_needed and issue_description" do
    book = Book.create!(title: "Select Test Book", book_type: :ebook, open_library_work_id: "OL_SELECT_TEST")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :searching,
      attention_needed: true,
      issue_description: "Manual selection required"
    )

    search_result = request.search_results.create!(
      guid: "select-test-guid",
      title: "Test Result",
      status: :pending,
      download_url: "http://example.com/test.torrent"
    )

    download = nil
    assert_enqueued_with(job: DownloadJob) do
      download = request.select_result!(search_result)
    end

    request.reload
    assert request.downloading?
    assert_not request.attention_needed?
    assert_nil request.issue_description
    assert search_result.reload.selected?
    assert download.queued?
  end


  test "can_retry? returns true for pending, not_found, and failed" do
    assert @pending.can_retry?
    assert @not_found_waiting.can_retry?
    assert requests(:failed_request).can_retry?

    downloading = Request.create!(
      book: books(:audiobook_acquired),
      user: users(:one),
      status: :downloading
    )
    assert_not downloading.can_retry?
  end

  test "can_retry? returns true when attention_needed is true" do
    # A downloading request normally cannot be retried
    downloading = Request.create!(
      book: books(:audiobook_acquired),
      user: users(:one),
      status: :downloading,
      attention_needed: false
    )
    assert_not downloading.can_retry?

    downloading.update!(attention_needed: true)
    assert downloading.can_retry?
  end

  test "can_retry? returns false for completed requests even with attention_needed" do
    completed = Request.create!(
      book: books(:audiobook_acquired),
      user: users(:one),
      status: :completed,
      attention_needed: true
    )
    assert_not completed.can_retry?
  end


  test "needs_manual_selection? returns true when searching with pending results" do
    book = Book.create!(title: "Manual Select Book", book_type: :ebook, open_library_work_id: "OL_MANUAL_SEL")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :searching
    )

    assert_not request.needs_manual_selection?

    request.search_results.create!(
      guid: "manual-sel-guid",
      title: "Test Result",
      status: :pending,
      download_url: "http://example.com/test.torrent"
    )

    assert request.needs_manual_selection?
  end

  test "needs_manual_selection? returns false for non-searching status" do
    book = Book.create!(title: "Non-Search Book", book_type: :ebook, open_library_work_id: "OL_NON_SEARCH")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :pending
    )

    request.search_results.create!(
      guid: "non-search-guid",
      title: "Test Result",
      status: :pending,
      download_url: "http://example.com/test.torrent"
    )

    assert_not request.needs_manual_selection?
  end

  test "needs_manual_selection? returns false when only selected results exist" do
    book = Book.create!(title: "Selected Book", book_type: :ebook, open_library_work_id: "OL_SELECTED")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :searching
    )

    request.search_results.create!(
      guid: "selected-guid",
      title: "Test Result",
      status: :selected,
      download_url: "http://example.com/test.torrent"
    )

    assert_not request.needs_manual_selection?
  end


  test "retry_due? returns true when next_retry_at is past" do
    assert requests(:not_found_retry_due).retry_due?
    assert_not @not_found_waiting.retry_due?
    assert_not @pending.retry_due?
  end

  test "next_retry_in_words returns human-readable time" do
    request = Request.create!(
      book: books(:audiobook_acquired),
      user: users(:one),
      status: :not_found,
      next_retry_at: 30.minutes.from_now
    )

    assert_match(/minutes/, request.next_retry_in_words)

    request.update!(next_retry_at: 5.hours.from_now)
    assert_match(/hours/, request.next_retry_in_words)

    request.update!(next_retry_at: 3.days.from_now)
    assert_match(/days/, request.next_retry_in_words)
  end

  test "next_retry_in_words returns nil when no retry scheduled" do
    assert_nil @pending.next_retry_in_words
  end

  test "next_retry_in_words returns nil when retry is past" do
    assert_nil requests(:not_found_retry_due).next_retry_in_words
  end


  test "can_be_cancelled? returns true for pending requests" do
    assert @pending.can_be_cancelled?
  end

  test "can_be_cancelled? returns true for searching requests" do
    searching = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :searching
    )
    assert searching.can_be_cancelled?
  end

  test "can_be_cancelled? returns true for not_found requests" do
    assert @not_found_waiting.can_be_cancelled?
  end

  test "can_be_cancelled? returns true for failed requests" do
    assert requests(:failed_request).can_be_cancelled?
  end

  test "can_be_cancelled? returns true for downloading requests" do
    downloading = Request.create!(
      book: books(:audiobook_acquired),
      user: users(:one),
      status: :downloading
    )
    assert downloading.can_be_cancelled?
  end

  test "can_be_cancelled? returns true for processing requests" do
    processing = Request.create!(
      book: books(:audiobook_acquired),
      user: users(:one),
      status: :processing
    )
    assert processing.can_be_cancelled?
  end

  test "can_be_cancelled? returns false for completed requests" do
    completed = Request.create!(
      book: books(:audiobook_acquired),
      user: users(:one),
      status: :completed
    )
    assert_not completed.can_be_cancelled?
  end

  test "select_result! associates the download with the selected result" do
    request = requests(:pending_request)
    result = search_results(:pending_result)

    download = request.select_result!(result)

    assert_equal result, download.search_result
  end

  test "select_result! cancels active downloads before queueing override" do
    request = requests(:pending_request)
    original_result = search_results(:selected_result)
    replacement_result = search_results(:pending_result)
    active_download = request.downloads.create!(
      name: original_result.title,
      search_result: original_result,
      status: :queued
    )

    assert_difference -> { request.downloads.count }, 1 do
      request.select_result!(replacement_result)
    end

    assert active_download.reload.failed?
    assert_equal replacement_result, request.downloads.order(:created_at).last.search_result
  end

  test "select_result! rejects an override while dispatch is in progress" do
    request = requests(:pending_request)
    replacement_result = search_results(:pending_result)
    request.downloads.create!(
      name: "Dispatch in progress",
      status: :downloading,
      external_id: nil,
      download_type: "dispatching"
    )

    assert_no_difference -> { request.downloads.count } do
      assert_raises(ArgumentError, match: /dispatch is in progress/) do
        request.select_result!(replacement_result)
      end
    end
  end

  test "cancel! removes active downloads from download client" do
    book = Book.create!(title: "Cancel Test Book", book_type: :ebook, open_library_work_id: "OL_CANCEL_TEST")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :downloading
    )

    download = request.downloads.create!(
      name: "Test Download",
      status: :downloading,
      external_id: "test-hash-123"
    )

    request.cancel!

    request.reload
    download.reload

    assert request.failed?
    assert download.failed?
  end

  test "cancel! commits its durable claim before remote client cleanup" do
    client = DownloadClient.create!(
      name: "Cancellation transaction boundary #{SecureRandom.hex(4)}",
      client_type: "qbittorrent",
      url: "http://localhost:8091",
      priority: 0,
      enabled: true
    )
    request = Request.create!(
      book: Book.create!(title: "Cancellation boundary", book_type: :ebook),
      user: users(:one),
      status: :downloading
    )
    download = request.downloads.create!(
      name: "Cancellation boundary",
      status: :downloading,
      external_id: "boundary-hash",
      download_client: client
    )
    transaction_depth = nil
    request_was_claimed = nil
    baseline_transaction_depth = ActiveRecord::Base.connection.open_transactions
    adapter = Object.new
    adapter.define_singleton_method(:remove_torrent) do |*_arguments, **_options|
      transaction_depth = ActiveRecord::Base.connection.open_transactions
      request_was_claimed = Request.find(request.id).failed?
      true
    end

    DownloadClients::Qbittorrent.stub(:new, ->(*) { adapter }) do
      request.cancel!
    end

    assert_equal baseline_transaction_depth, transaction_depth
    assert request_was_claimed
    assert request.reload.failed?
    assert download.reload.failed?
  end

  test "cancel_download schedules cleanup when the client does not confirm removal" do
    client = DownloadClient.create!(
      name: "Cancellation SABnzbd",
      client_type: "sabnzbd",
      url: "http://localhost:8089",
      api_key: "cancel-api-key",
      priority: 0,
      enabled: true
    )
    request = requests(:pending_request)
    download = request.downloads.create!(
      name: "Client dispatch",
      status: :downloading,
      external_id: "SABnzbd_nzo_cancel",
      download_client: client
    )

    VCR.turned_off do
      stub_request(:get, "http://localhost:8089/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete"))
        .to_return(status: 200, body: { "status" => false }.to_json)
      stub_request(:get, "http://localhost:8089/api")
        .with(query: hash_including("mode" => "history", "name" => "delete"))
        .to_return(status: 200, body: { "status" => false }.to_json)

      assert_enqueued_with(
        job: StaleClientDispatchCleanupJob,
        args: [ client.id.to_s, "SABnzbd_nzo_cancel" ]
      ) do
        request.cancel_download(download)
      end
    end

    assert download.reload.failed?
  end

  test "cancel! also cancels paused downloads" do
    book = Book.create!(title: "Paused Cancel Book", book_type: :ebook, open_library_work_id: "OL_PAUSED_CANCEL")
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :downloading
    )

    paused_download = request.downloads.create!(
      name: "Paused Download",
      status: :paused,
      external_id: "paused-hash-123"
    )

    request.cancel!

    request.reload
    paused_download.reload

    assert request.failed?
    assert paused_download.failed?
  end
end
