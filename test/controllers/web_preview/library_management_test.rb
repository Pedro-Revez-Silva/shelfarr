# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/consumer_test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class WebPreview::LibraryManagementTest < ActionDispatch::IntegrationTest
  include ConsumerTestHelper
  include WebPreviewTestHelper
  include ActiveJob::TestHelper

  NOTHING_TO_RETRY = "This book has no post-processing that can be retried now."
  QUEUED = { "outcome" => "queued", "message" => "Post-processing has been queued for retry." }.freeze

  setup do
    prepare_consumer_library
    @previous_enabled = ENV[WebPreview::Access::VARIABLE]
    @member = users(:one)
    @admin = users(:two)
    ENV[WebPreview::Access::VARIABLE] = [ @member, @admin ].map { |user| user.id.to_s }.join(",")
    Book.where.not(id: [ @ebook.id, @audiobook.id ]).update_all(file_path: nil)
  end

  teardown do
    ENV[WebPreview::Access::VARIABLE] = @previous_enabled
    FileUtils.remove_entry(@root)
  end

  def as(user)
    sign_out if @signed_in
    sign_in_as(user)
    @signed_in = user
  end

  def detail(book = @ebook)
    preview_get "#{web_preview_api_library_path}/#{book.id}", user: @signed_in
    assert_response :success
    response.parsed_body.fetch("publication")
  end

  def management(book = @ebook)
    detail(book).fetch("management")
  end

  def retry_post_processing(book = @ebook, headers: account_headers(@signed_in))
    post "#{web_preview_api_library_path}/#{book.id}/retry_post_processing", params: {}, headers: headers, as: :json
    response.parsed_body
  end

  def failed_post_processing(book = @ebook, owner: "failed-owner")
    request = Request.create!(book: book, user: @member, status: :processing, attention_needed: true, issue_description: "Post-processing failed: the folder could not be written")
    download = request.downloads.create!(name: "Finished", status: :completed, post_processing_job_id: owner)
    [ request, download ]
  end

  def assert_unchanged(request, download)
    assert request.reload.attention_needed?
    assert_equal "processing", request.status
    assert_equal "Post-processing failed: the folder could not be written", request.issue_description
    assert_equal "failed-owner", download.reload.post_processing_job_id
  end

  def while_retry_waits(change, &block)
    original = WebPreview::LibraryManagement.method(:new)
    waiting = lambda do |book|
      management = original.call(book)
      found = management.retry_request
      management.define_singleton_method(:retry_request) { found.tap { change.call } }
      management
    end
    WebPreview::LibraryManagement.stub(:new, waiting, &block)
  end

  test "members see no location or attention, and their retry is not found and changes nothing" do
    request, download = failed_post_processing
    as(@member)
    publication = detail
    assert_not publication.key?("management")
    assert_not_includes response.body, @root
    assert_not_includes response.body, "Post-processing failed"

    assert_no_enqueued_jobs do
      assert_equal({ "error" => "not_found" }, retry_post_processing)
    end
    assert_response :not_found
    assert_unchanged(request, download)
  end

  test "administrators read the file location and the attention the classic page showed, and nothing else differs" do
    as(@admin)
    assert_equal({ "file_location" => @epub_path, "attention" => nil, "removal" => removal_for(@ebook) }, management)
    assert_equal({ "file_location" => @audio_path, "attention" => nil, "removal" => removal_for(@audiobook) }, management(@audiobook))

    request = Request.create!(book: @ebook, user: @member, status: :processing, attention_needed: true, issue_description: "  ")
    assert_equal({ "issue" => "This book needs attention.", "retryable" => false }, management.fetch("attention"))
    request.update!(issue_description: "x" * 900)
    ownerless = request.downloads.create!(name: "Finished without an owner", status: :completed)
    assert_equal({ "issue" => "x" * 500, "retryable" => false }, management.fetch("attention"))
    ownerless.update!(post_processing_job_id: "owner")
    assert_equal({ "issue" => "x" * 500, "retryable" => true }, management.fetch("attention"))

    administrator_view = detail.except("management")
    as(@member)
    assert_equal administrator_view, detail
  end

  test "the details read checks the role again and leaves out the location for an administrator demoted while it was built" do
    failed_post_processing
    as(@admin)
    original = WebPreview::BookPage.method(:path_for)
    demote = lambda do |book|
      @admin.update_column(:role, User.roles.fetch("user"))
      original.call(book)
    end
    WebPreview::BookPage.stub(:path_for, demote) do
      assert_not detail.key?("management")
    end
    assert_not_includes response.body, @root
    assert_not_includes response.body, "Post-processing failed"
  end

  test "retry queues the failed post-processing through the domain transition and then has nothing left to retry" do
    request, download = failed_post_processing
    as(@admin)
    assert management.dig("attention", "retryable")

    retry_job = assert_enqueued_with(job: PostProcessingJob, args: ->(args) { args == [ download.id, 0, "failed-owner" ] }) do
      assert_equal({ "account" => @admin.id.to_s, "retry" => QUEUED, "can_manage" => true }, retry_post_processing)
    end
    assert_response :success
    assert_not request.reload.attention_needed?
    assert_nil request.issue_description
    assert_equal "processing", request.status
    assert_equal retry_job.job_id, download.reload.post_processing_job_id
    assert_nil management.fetch("attention")

    assert_no_enqueued_jobs do
      assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
    end
    assert_response :conflict
  end

  test "retry recovers an archive-only replacement that failed after an earlier successful import" do
    request = Request.create!(book: @ebook, user: @member, status: :processing, attention_needed: true, issue_description: "The release is an archive. Unpack it, then retry.")
    imported = request.downloads.create!(name: "First copy", status: :completed, created_at: 2.days.ago, updated_at: 2.days.ago)
    replacement = request.downloads.create!(name: "Archive-only replacement", status: :failed, post_processing_job_id: "archive-owner")
    as(@admin)
    assert management.dig("attention", "retryable")

    retry_job = assert_enqueued_with(job: PostProcessingJob, args: ->(args) { args == [ replacement.id, 0, "archive-owner" ] }) do
      assert_equal({ "account" => @admin.id.to_s, "retry" => QUEUED, "can_manage" => true }, retry_post_processing)
    end
    assert_response :success
    assert_equal "completed", replacement.reload.status
    assert_equal retry_job.job_id, replacement.post_processing_job_id
    assert_nil imported.reload.post_processing_job_id
    assert_not request.reload.attention_needed?
  end

  test "an archive-only failure on a request with no earlier completed download is refused as the classic Library refuses it" do
    request = Request.create!(book: @ebook, user: @member, status: :processing, attention_needed: true, issue_description: "The release is an archive. Unpack it, then retry.")
    archive = request.downloads.create!(name: "Archive-only replacement of an uploaded copy", status: :failed, post_processing_job_id: "archive-owner")
    as(@admin)
    assert_equal false, management.dig("attention", "retryable")

    assert_no_enqueued_jobs do
      assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
    end
    assert_response :conflict
    assert request.reload.attention_needed?
    assert_equal "processing", request.status
    assert_equal [ "failed", "archive-owner" ], [ archive.reload.status, archive.post_processing_job_id ]
  end

  test "an archive superseded by a later choice of copy is not retried from the Library, on its own request or a later one" do
    older = Request.create!(book: @ebook, user: @member, status: :not_found, attention_needed: true, issue_description: "Nothing was found.")
    request = Request.create!(book: @ebook, user: @member, status: :failed, attention_needed: true, issue_description: "The download client lost the second copy.")
    request.downloads.create!(name: "First copy", status: :completed, created_at: 2.days.ago, updated_at: 2.days.ago)
    superseded = request.search_results.create!(guid: "archive-copy", title: "Archive copy", source: SearchResult::SOURCE_PROWLARR, status: :rejected)
    request.search_results.create!(guid: "second-copy", title: "Second copy", source: SearchResult::SOURCE_PROWLARR, status: :selected)
    archive = request.downloads.create!(name: "Archive-only replacement", status: :failed, search_result: superseded, post_processing_job_id: "archive-owner")
    as(@admin)
    assert_equal({ "issue" => "Nothing was found.", "retryable" => false }, management.fetch("attention"))

    assert_no_enqueued_jobs do
      assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
    end
    assert_response :conflict
    assert [ older, request ].all? { |attention| attention.reload.attention_needed? }
    assert_equal [ "failed", "archive-owner" ], [ archive.reload.status, archive.post_processing_job_id ]
  end

  test "the Library refuses when the archive Retry would pick next is superseded, even if a current archive is older" do
    request = Request.create!(book: @ebook, user: @member, status: :failed, attention_needed: true, issue_description: "The archive could not be imported.")
    request.downloads.create!(name: "First copy", status: :completed, created_at: 3.days.ago, updated_at: 3.days.ago)
    current = request.search_results.create!(guid: "current-copy", title: "Current copy", source: SearchResult::SOURCE_PROWLARR, status: :selected)
    replaced = request.search_results.create!(guid: "replaced-copy", title: "Replaced copy", source: SearchResult::SOURCE_PROWLARR, status: :rejected)
    current_archive = request.downloads.create!(name: "Current archive", status: :failed, search_result: current, post_processing_job_id: "current-owner", updated_at: 2.days.ago)
    replaced_archive = request.downloads.create!(name: "Replaced archive", status: :failed, search_result: replaced, post_processing_job_id: "replaced-owner", updated_at: 1.day.ago)
    as(@admin)
    assert_equal false, management.dig("attention", "retryable")

    assert_no_enqueued_jobs do
      assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
    end
    assert_response :conflict
    assert request.reload.attention_needed?
    assert_equal [ "current-owner", "replaced-owner" ], [ current_archive.reload.post_processing_job_id, replaced_archive.reload.post_processing_job_id ]
  end

  test "a copy chosen while the Library retry waits for the lock leaves the replaced archive and the new issue alone" do
    request = Request.create!(book: @ebook, user: @member, status: :failed, attention_needed: true, issue_description: "The archive could not be imported.")
    request.downloads.create!(name: "First copy", status: :completed, created_at: 3.days.ago, updated_at: 3.days.ago)
    chosen = request.search_results.create!(guid: "chosen-copy", title: "Chosen copy", source: SearchResult::SOURCE_PROWLARR, status: :selected)
    later = request.search_results.create!(guid: "later-copy", title: "Later copy", source: SearchResult::SOURCE_PROWLARR, status: :pending)
    archive = request.downloads.create!(name: "Archive", status: :failed, search_result: chosen, post_processing_job_id: "archive-owner")
    as(@admin)
    assert_equal true, management.dig("attention", "retryable")

    choose_later_copy = lambda do
      chosen.update_columns(status: SearchResult.statuses.fetch("rejected"))
      later.update_columns(status: SearchResult.statuses.fetch("selected"))
      request.update_columns(issue_description: "No download client could take the later copy.")
    end
    while_retry_waits(choose_later_copy) do
      assert_no_enqueued_jobs do
        assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
      end
    end
    assert_response :conflict
    assert_equal [ true, "No download client could take the later copy." ], [ request.reload.attention_needed?, request.issue_description ]
    assert_equal [ "failed", "archive-owner" ], [ archive.reload.status, archive.post_processing_job_id ]
  end

  test "a book with nothing to retry is refused without touching its requests" do
    as(@admin)
    assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
    assert_response :conflict

    failed = Request.create!(book: @ebook, user: @member, status: :failed, attention_needed: true, issue_description: "No download finished")
    ownerless = failed.downloads.create!(name: "Finished without an owner", status: :completed)
    assert_no_enqueued_jobs do
      assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
    end
    assert_response :conflict
    assert failed.reload.attention_needed?
    assert_equal "failed", failed.status
    assert_nil ownerless.reload.post_processing_job_id
  end

  test "retry that cannot be queued keeps the recovery claim and says the watchdog will retry" do
    request, download = failed_post_processing(@audiobook)
    as(@admin)
    failed_job = PostProcessingJob.new(0)
    PostProcessingJob.stub(:new, failed_job) do
      failed_job.stub(:enqueue, false) do
        assert_equal({ "account" => @admin.id.to_s, "retry" => { "outcome" => "recovery_pending", "message" => "The retry could not be queued now. Shelfarr kept its recovery claim and will retry by itself." },
          "can_manage" => true }, retry_post_processing(@audiobook))
      end
    end
    assert_response :success
    assert_not request.reload.attention_needed?
    assert_equal failed_job.job_id, download.reload.post_processing_job_id
  end

  test "a caller demoted after the retry was admitted is told the outcome without the book's location or issue" do
    request, download = failed_post_processing
    as(@admin)
    job = PostProcessingJob.new(0)
    demote_while_enqueuing = lambda do
      @admin.update_column(:role, User.roles.fetch("user"))
      true
    end
    PostProcessingJob.stub(:new, job) do
      job.stub(:enqueue, demote_while_enqueuing) do
        assert_equal({ "account" => @admin.id.to_s, "retry" => QUEUED, "can_manage" => false }, retry_post_processing)
      end
    end
    assert_response :success
    assert_not_includes response.body, @root
    assert_not request.reload.attention_needed?
    assert_equal job.job_id, download.reload.post_processing_job_id
  end

  test "a session ended after the retry was admitted receives no retry or management data" do
    request, download = failed_post_processing
    as(@admin)
    job = PostProcessingJob.new(0)
    sign_out_while_enqueuing = lambda do
      Session.where(user: @admin).delete_all
      true
    end
    PostProcessingJob.stub(:new, job) do
      job.stub(:enqueue, sign_out_while_enqueuing) do
        assert_equal({ "error" => "signed_out" }, retry_post_processing)
      end
    end
    assert_response :unauthorized
    assert_not request.reload.attention_needed?
    assert_equal job.job_id, download.reload.post_processing_job_id
  end

  test "a retry another administrator already started while this one waited says so and queues nothing" do
    request, download = failed_post_processing
    as(@admin)
    other = -> { request.update_columns(attention_needed: false, issue_description: nil) }
    while_retry_waits(other) do
      assert_no_enqueued_jobs do
        assert_equal({ "account" => @admin.id.to_s, "retry" => { "outcome" => "active", "message" => "A retry of this book's post-processing has already started. Shelfarr finishes it or retries it by itself." },
          "can_manage" => true }, retry_post_processing)
      end
    end
    assert_response :success
    assert_equal "failed-owner", download.reload.post_processing_job_id
  end

  test "a retry whose administrator is demoted, deactivated or signed out while it waits changes nothing" do
    request, download = failed_post_processing
    outcomes = {
      "demoted" => [ -> { @admin.update_column(:role, User.roles.fetch("user")) }, { "error" => "not_found" }, :not_found ],
      "deactivated" => [ -> { @admin.update_column(:deleted_at, Time.current) }, { "error" => "not_found" }, :not_found ],
      "signed out" => [ -> { Session.where(user: @admin).delete_all }, { "error" => "signed_out" }, :unauthorized ],
      "past its session's maximum age" => [ -> { Session.where(user: @admin).update_all(created_at: 31.days.ago) }, { "error" => "signed_out" }, :unauthorized ]
    }
    outcomes.each do |name, (change, error, status)|
      as(@admin)
      while_retry_waits(change) do
        assert_no_enqueued_jobs { assert_equal error, retry_post_processing, name }
      end
      assert_response status, name
      assert_unchanged(request, download)
      @admin.update_columns(role: User.roles.fetch("admin"), deleted_at: nil)
    end
  end

  test "a caller demoted or signed out while another retry starts is refused rather than told it is running" do
    request, download = failed_post_processing
    other_retry = -> { request.update_columns(attention_needed: false, issue_description: nil) }
    outcomes = {
      "demoted" => [ -> { @admin.update_column(:role, User.roles.fetch("user")) }, { "error" => "not_found" }, :not_found ],
      "signed out" => [ -> { Session.where(user: @admin).delete_all }, { "error" => "signed_out" }, :unauthorized ]
    }
    outcomes.each do |name, (change, error, status)|
      as(@admin)
      request.update_columns(attention_needed: true, issue_description: "Post-processing failed: the folder could not be written")
      while_retry_waits(-> { other_retry.call; change.call }) do
        assert_no_enqueued_jobs { assert_equal error, retry_post_processing, name }
      end
      assert_response status, name
      assert_equal "failed-owner", download.reload.post_processing_job_id, name
      @admin.update_columns(role: User.roles.fetch("admin"))
    end
  end

  test "a caller demoted while asking about a book with nothing to retry is refused, not told there is nothing to retry" do
    Request.create!(book: @ebook, user: @member, status: :failed, attention_needed: true, issue_description: "No download finished")
    as(@admin)
    while_retry_waits(-> { @admin.update_column(:role, User.roles.fetch("user")) }) do
      assert_equal({ "error" => "not_found" }, retry_post_processing)
    end
    assert_response :not_found
  end

  test "an older issue on another request does not hide the post-processing that can be retried" do
    older = Request.create!(book: @ebook, user: @member, status: :not_found, attention_needed: true, issue_description: "No copy was found")
    request, download = failed_post_processing
    as(@admin)
    assert_equal({ "issue" => "Post-processing failed: the folder could not be written", "retryable" => true }, management.fetch("attention"))

    retry_job = assert_enqueued_with(job: PostProcessingJob, args: ->(args) { args == [ download.id, 0, "failed-owner" ] }) do
      assert_equal({ "account" => @admin.id.to_s, "retry" => QUEUED, "can_manage" => true }, retry_post_processing)
    end
    assert_equal retry_job.job_id, download.reload.post_processing_job_id
    assert_not request.reload.attention_needed?
    assert older.reload.attention_needed?
    assert_equal({ "issue" => "No copy was found", "retryable" => false }, management.fetch("attention"))
  end

  test "another account, a missing token, a demoted administrator and a signed-out session change nothing" do
    request, download = failed_post_processing
    as(@admin)
    assert_equal({ "error" => "account_changed" }, retry_post_processing(headers: account_headers(@member)))
    assert_response :unauthorized

    with_forgery_protection do
      assert_equal({ "error" => "invalid_csrf" }, retry_post_processing)
      assert_response :unprocessable_entity
    end

    @admin.update!(role: :user)
    assert_equal({ "error" => "not_found" }, retry_post_processing)
    assert_response :not_found
    @admin.update!(role: :admin)

    sign_out
    assert_equal({ "error" => "signed_out" }, retry_post_processing)
    assert_response :unauthorized
    assert_no_enqueued_jobs
    assert_unchanged(request, download)
  end

  def removal_for(book)
    { "revision" => book.reload.record_removal_revision }
  end

  def remove(book = @ebook, revision: management(book).dig("removal", "revision"), headers: account_headers(@signed_in), **extra)
    post "#{web_preview_api_library_path}/#{book.id}/removal", params: { revision: revision, **extra }.compact, headers: headers, as: :json
    response.parsed_body
  end

  test "an administrator removes the record and its requests, and the files stay byte for byte" do
    request = Request.create!(book: @ebook, user: @member, status: :completed)
    epub_bytes = File.binread(@epub_path)
    as(@admin)
    revision = management.dig("removal", "revision")

    assert_difference -> { ActivityLog.where(action: "book.deleted").count }, 1 do
      assert_equal({ "account" => @admin.id.to_s, "removal" => { "files" => "kept", "message" => "The book, its requests and their uploads were removed. The book's library files were kept on disk." } },
        remove(revision: revision, files: "delete", delete_files: "1"))
    end
    assert_response :success
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_not Book.exists?(@ebook.id)
    assert_not Request.exists?(request.id)
    assert_equal epub_bytes, File.binread(@epub_path)
    assert File.exist?(@audio_path)
  end

  test "a request added after the removal was shown is refused and nothing changes" do
    as(@admin)
    revision = management.dig("removal", "revision")
    added = Request.create!(book: @ebook, user: @member, status: :completed)

    assert_equal({ "error" => "book_changed", "message" => Book::RECORD_REMOVAL_CHANGED_MESSAGE }, remove(revision: revision))
    assert_response :conflict
    assert Book.exists?(@ebook.id)
    assert_equal "completed", added.reload.status
    assert_not_equal revision, management.dig("removal", "revision")
  end

  test "a book whose location changed after it was shown is refused and keeps its files" do
    as(@admin)
    revision = management.dig("removal", "revision")
    moved = File.join(@root, "Moved.epub")
    FileUtils.cp(@epub_path, moved)
    @ebook.update!(file_path: moved)

    assert_equal "book_changed", remove(revision: revision).fetch("error")
    assert_response :conflict
    assert_equal moved, @ebook.reload.file_path
    assert File.exist?(moved)
    assert File.exist?(@epub_path)
  end

  test "a book edited at the same path after it was shown is refused" do
    as(@admin)
    revision = management.dig("removal", "revision")
    travel 1.second do
      @ebook.update!(title: "A Different Book")
    end

    assert_equal "book_changed", remove(revision: revision).fetch("error")
    assert_response :conflict
    assert Book.exists?(@ebook.id)
  end

  test "a book edited while its client jobs stop is refused as changed" do
    request = Request.create!(book: @ebook, user: @member, status: :completed)
    as(@admin)
    revision = management.dig("removal", "revision")
    rename = ->(*) { travel(1.second) { @ebook.reload.update!(title: "Renamed meanwhile") } }
    Request.stub(:remove_download_client_jobs!, rename) { remove(revision: revision) }

    assert_equal({ "error" => "book_changed", "message" => Book::RECORD_REMOVAL_CHANGED_MESSAGE }, response.parsed_body)
    assert_response :conflict
    assert Book.exists?(@ebook.id)
    assert Request.exists?(request.id)
  end

  test "a removal without the revision the page showed is refused before anything is read" do
    as(@admin)
    [ nil, "", "abc", "g" * 64, [ "a" * 64 ] ].each do |revision|
      post "#{web_preview_api_library_path}/#{@ebook.id}/removal", params: { revision: revision }, headers: account_headers(@admin), as: :json
      assert_response :bad_request, revision.inspect
      assert_equal({ "error" => "invalid_request", "message" => "Confirm the removal of the book as it is shown now." }, response.parsed_body)
    end
    assert Book.exists?(@ebook.id)
  end

  test "a book the domain will not remove yet is kept and the reason is returned" do
    request = Request.create!(book: @ebook, user: @member, status: :completed)
    @ebook.update_columns(acquisition_reservation_token: "recovering")
    as(@admin)

    assert_equal({ "error" => "removal_blocked", "message" => "An acquisition still owns a recovery reservation for this book" }, remove)
    assert_response :conflict
    assert Book.exists?(@ebook.id)
    assert Request.exists?(request.id)
  end

  test "members, other accounts, a demoted administrator and a signed-out session cannot remove a book" do
    as(@admin)
    revision = management.dig("removal", "revision")
    as(@member)
    assert_equal({ "error" => "not_found" }, remove(revision: revision))
    assert_response :not_found

    as(@admin)
    assert_equal({ "error" => "account_changed" }, remove(revision: revision, headers: account_headers(@member)))
    assert_response :unauthorized

    with_forgery_protection do
      assert_equal({ "error" => "invalid_csrf" }, remove(revision: revision))
      assert_response :unprocessable_entity
    end

    @admin.update!(role: :user)
    assert_equal({ "error" => "not_found" }, remove(revision: revision))
    @admin.update!(role: :admin)

    sign_out
    assert_equal({ "error" => "signed_out" }, remove(revision: revision))
    assert_response :unauthorized
    assert Book.exists?(@ebook.id)
    assert File.exist?(@epub_path)
  end

  test "an administrator demoted once the removal holds the book lock is refused and nothing is removed" do
    Request.create!(book: @ebook, user: @member, status: :completed)
    as(@admin)
    revision = management.dig("removal", "revision")
    locking = Book.instance_method(:lock_for_record_removal!)
    admin = @admin
    Book.define_method(:lock_for_record_removal!) do
      locking.bind_call(self).tap { admin.update_column(:role, User.roles.fetch("user")) }
    end
    remove(revision: revision)
    assert_response :not_found
    assert Book.exists?(@ebook.id)
    assert_equal 1, @ebook.requests.count
  ensure
    Book.define_method(:lock_for_record_removal!, locking)
  end

  test "a role or session lost while client jobs stop is caught by the final locked check" do
    as(@admin)
    [
      [ -> { @admin.update_column(:role, User.roles.fetch("user")) }, :not_found, -> { @admin.update_column(:role, User.roles.fetch("admin")) } ],
      [ -> { Session.where(user_id: @admin.id).delete_all }, :unauthorized, -> { as(@admin) } ]
    ].each do |lose, status, restore|
      request = Request.create!(book: @ebook, user: @member, status: :completed)
      revision = management.dig("removal", "revision")
      Request.stub(:remove_download_client_jobs!, ->(*) { lose.call }) { remove(revision: revision) }
      assert_response status
      assert Book.exists?(@ebook.id)
      assert Request.exists?(request.id)
      restore.call
      request.destroy!
    end
  end

  test "the old removal address and the classic delete-files form stay as they were" do
    as(@admin)
    post "#{web_preview_api_library_path}/#{@ebook.id}/remove", params: { delete_files: true }, headers: account_headers(@admin), as: :json
    assert_response :not_found
    assert Book.exists?(@ebook.id)
    assert File.exist?(@epub_path)
  end
end
