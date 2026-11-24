# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/consumer_test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class WebPreview::LibraryManagementTest < ActionDispatch::IntegrationTest
  include ConsumerTestHelper
  include WebPreviewTestHelper
  include ActiveJob::TestHelper

  CHANGED = "This book changed since the page was read. The page now shows it as it is; check what removing it does and choose again."
  FILES_KEPT = "Shelfarr stopped removing this book's files because it could not do so safely. The library record was kept; check the location on disk before trying again."
  NOTHING_TO_RETRY = "This book has no post-processing that can be retried now."

  setup do
    prepare_consumer_library
    @previous_enabled = ENV[WebPreview::Access::VARIABLE]
    @member = users(:one)
    @admin = users(:two)
    ENV[WebPreview::Access::VARIABLE] = [ @member, @admin ].map { |user| user.id.to_s }.join(",")
    Book.where.not(id: [ @ebook.id, @audiobook.id ]).update_all(file_path: nil)
    @outside = Dir.mktmpdir("library-management-outside")
  end

  teardown do
    ENV[WebPreview::Access::VARIABLE] = @previous_enabled
    FileUtils.remove_entry(@root)
    FileUtils.remove_entry(@outside)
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

  def remove(book = @ebook, delete_files:, revision: management(book).fetch("revision"), headers: account_headers(@signed_in))
    post web_preview_api_library_remove_path(book), params: { expected_revision: revision, delete_files: delete_files }, headers: headers, as: :json
    response.parsed_body
  end

  def retry_post_processing(book = @ebook)
    post web_preview_api_library_retry_post_processing_path(book), params: {}, headers: account_headers(@signed_in), as: :json
    response.parsed_body
  end

  def failed_post_processing(book = @ebook, owner: "failed-owner")
    request = Request.create!(book: book, user: @member, status: :processing, attention_needed: true, issue_description: "Post-processing failed: the folder could not be written")
    download = request.downloads.create!(name: "Finished", status: :completed, post_processing_job_id: owner)
    [ request, download ]
  end

  test "members see no management, and its actions are not found and change nothing" do
    request, download = failed_post_processing
    as(@member)
    publication = detail
    assert_not publication.key?("management")
    assert_not_includes response.body, @root
    assert_not_includes response.body, "Post-processing failed"
    revision = WebPreview::LibraryManagement.facts(@ebook).revision

    assert_no_enqueued_jobs do
      assert_equal({ "error" => "not_found" }, retry_post_processing)
      assert_response :not_found
      [ true, false ].each do |delete_files|
        assert_equal({ "error" => "not_found" }, remove(delete_files: delete_files, revision: revision))
        assert_response :not_found
      end
    end
    assert File.exist?(@epub_path)
    assert Book.exists?(@ebook.id)
    assert request.reload.attention_needed?
    assert_equal "failed-owner", download.reload.post_processing_job_id
  end

  test "administrators read the file location, the attention state and what removal touches" do
    as(@admin)
    assert_equal({ "revision" => WebPreview::LibraryManagement.facts(@ebook).revision, "file_location" => @epub_path, "attention" => nil,
      "removal" => { "requests" => 0, "library_platform" => nil } }, management)
    assert_match(/\A\h{32}\z/, management.fetch("revision"))

    request = Request.create!(book: @ebook, user: @member, status: :processing, attention_needed: true, issue_description: "  ")
    assert_equal({ "issue" => "This book needs attention.", "retryable" => false }, management.fetch("attention"))
    request.update!(issue_description: "x" * 900)
    ownerless = request.downloads.create!(name: "Finished without an owner", status: :completed)
    assert_equal({ "issue" => "x" * 500, "retryable" => false }, management.fetch("attention"))
    ownerless.update!(post_processing_job_id: "owner")
    assert_equal({ "issue" => "x" * 500, "retryable" => true }, management.fetch("attention"))
    LibraryPlatformClient.stub(:configured?, true) do
      assert_equal({ "requests" => 1, "library_platform" => "Audiobookshelf" }, management.fetch("removal"))
      SettingsService.set(:library_platform, "grimmory")
      assert_equal({ "requests" => 1, "library_platform" => nil }, management.fetch("removal"))
    end
    administrator_view = detail.except("management")
    as(@member)
    assert_equal administrator_view, detail
  end

  test "retry queues the failed post-processing through the domain transition and then has nothing left to retry" do
    request, download = failed_post_processing
    as(@admin)
    assert management.dig("attention", "retryable")

    retry_job = assert_enqueued_with(job: PostProcessingJob, args: ->(args) { args == [ download.id, 0, "failed-owner" ] }) do
      assert_equal({ "account" => @admin.id.to_s, "retry" => { "outcome" => "queued", "message" => "Post-processing has been queued for retry." } }, retry_post_processing)
    end
    assert_response :success
    assert_not request.reload.attention_needed?
    assert_equal "processing", request.status
    assert_equal retry_job.job_id, download.reload.post_processing_job_id
    assert_nil management.fetch("attention")

    assert_no_enqueued_jobs do
      assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
    end
    assert_response :conflict
  end

  test "retry keeps the recovery claim when it cannot be queued and refuses a book with nothing to retry" do
    as(@admin)
    assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
    assert_response :conflict
    Request.create!(book: @ebook, user: @member, status: :failed, attention_needed: true, issue_description: "No download finished")
    assert_equal({ "error" => "cannot_retry", "message" => NOTHING_TO_RETRY }, retry_post_processing)
    assert_response :conflict

    request, download = failed_post_processing(@audiobook)
    failed_job = PostProcessingJob.new(0)
    PostProcessingJob.stub(:new, failed_job) do
      failed_job.stub(:enqueue, false) do
        assert_equal({ "outcome" => "recovery_pending", "message" => "The retry could not be queued now. Shelfarr kept its recovery claim and will retry by itself." },
          retry_post_processing(@audiobook).fetch("retry"))
      end
    end
    assert_not request.reload.attention_needed?
    assert_equal failed_job.job_id, download.reload.post_processing_job_id
  end

  test "retry by an administrator demoted while it waits for the lock changes nothing" do
    request, download = failed_post_processing
    as(@admin)
    original = WebPreview::LibraryManagement.method(:new)
    demote = lambda do |book|
      @admin.update_column(:role, User.roles.fetch("user"))
      original.call(book)
    end
    WebPreview::LibraryManagement.stub(:new, demote) do
      assert_no_enqueued_jobs do
        assert_equal({ "error" => "not_found" }, retry_post_processing)
      end
    end
    assert_response :not_found
    assert request.reload.attention_needed?
    assert_equal "failed-owner", download.reload.post_processing_job_id
  end

  test "removing only the library record keeps the files and the platform item" do
    Request.create!(book: @ebook, user: @member, status: :completed)
    as(@admin)
    platform_calls = []
    LibraryPlatformClient.stub(:configured?, true) do
      LibraryPlatformClient.stub(:delete_item_by_path, ->(path) { platform_calls << path }) do
        assert_equal({ "account" => @admin.id.to_s, "removed" => { "id" => @ebook.id.to_s, "files_deleted" => false } }, remove(delete_files: false))
      end
    end
    assert_response :success
    assert_not Book.exists?(@ebook.id)
    assert_empty Request.where(book_id: @ebook.id)
    assert File.exist?(@epub_path)
    assert_empty platform_calls
    assert ActivityLog.where(action: "book.deleted", trackable_id: @ebook.id).exists?
    assert Book.exists?(@audiobook.id)
  end

  test "removing the record and its files deletes the managed file and the platform item" do
    as(@admin)
    platform_calls = []
    LibraryPlatformClient.stub(:configured?, true) do
      LibraryPlatformClient.stub(:delete_item_by_path, ->(path) { platform_calls << path }) do
        assert_equal({ "id" => @ebook.id.to_s, "files_deleted" => true }, remove(delete_files: true).fetch("removed"))
      end
    end
    assert_response :success
    assert_not Book.exists?(@ebook.id)
    assert_not File.exist?(@epub_path)
    assert_equal [ @epub_path ], platform_calls
    assert File.exist?(@audio_path)
  end

  test "a file outside the library folders or reached through a symbolic link is kept with its record" do
    as(@admin)
    outside_path = File.join(@outside, "Outside.epub")
    write_consumer_epub(outside_path)
    outside = Book.create!(title: "Outside the library", author: "A. Stranger", book_type: :ebook, file_path: outside_path)
    linked_folder = File.join(@root, "linked")
    File.symlink(@outside, linked_folder)
    linked_path = File.join(linked_folder, "Outside.epub")
    linked = Book.create!(title: "Through a link", author: "A. Stranger", book_type: :ebook, file_path: linked_path)

    [ outside, linked ].each do |book|
      assert_equal({ "error" => "cannot_remove", "message" => FILES_KEPT }, remove(book, delete_files: true))
      assert_response :conflict
      assert Book.exists?(book.id)
    end
    assert File.exist?(outside_path)
    assert File.symlink?(linked_folder)

    assert_equal({ "id" => linked.id.to_s, "files_deleted" => false }, remove(linked, delete_files: false).fetch("removed"))
    assert File.exist?(outside_path)
  end

  test "a book whose work is still running is refused with the domain's reason" do
    request, download = failed_post_processing
    request.update!(attention_needed: false, issue_description: nil)
    queue_job = SolidQueue::Job.create!(active_job_id: "failed-owner", class_name: "PostProcessingJob", queue_name: "default",
      arguments: { "job_class" => "PostProcessingJob", "arguments" => [] }, priority: 0, scheduled_at: Time.current)
    as(@admin)

    assert_no_difference [ "Book.count", "Request.count", "Download.count" ] do
      body = remove(delete_files: true)
      assert_equal "cannot_remove", body.fetch("error")
      assert_match(/post-processing/i, body.fetch("message"))
    end
    assert_response :conflict
    assert File.exist?(@epub_path)
    assert_equal "failed-owner", download.reload.post_processing_job_id
  ensure
    SolidQueue::ReadyExecution.where(job_id: queue_job.id).delete_all if queue_job
    queue_job&.delete
  end

  test "a change after the page was read is refused before anything is touched" do
    as(@admin)
    moved_path = File.join(@root, "Moved.epub")
    write_consumer_epub(moved_path)
    changes = {
      "a new request" => -> { Request.create!(book: @ebook, user: @member, status: :failed) },
      "a request that started needing attention" => -> { @ebook.requests.sole.update!(attention_needed: true) },
      "a moved file" => -> { @ebook.update!(file_path: moved_path) },
      "a library platform that was connected" => -> { SettingsService.set(:audiobookshelf_url, "http://127.0.0.1:9") && SettingsService.set(:audiobookshelf_api_key, "local-test-key") }
    }
    changes.each do |name, change|
      revision = management.fetch("revision")
      change.call
      assert_no_difference [ "Book.count", "Request.count" ] do
        assert_equal({ "error" => "library_changed", "message" => CHANGED }, remove(delete_files: true, revision: revision), name)
      end
      assert_response :conflict
      assert File.exist?(@epub_path), name
      assert File.exist?(moved_path), name
    end
  end

  test "a file that moves or a platform connected while download-client jobs are being stopped stops the removal" do
    Request.create!(book: @ebook, user: @member, status: :completed)
    as(@admin)
    moved_path = File.join(@root, "Moved.epub")
    write_consumer_epub(moved_path)
    platform_calls = []
    changes = [
      -> { Book.where(id: @ebook.id).update_all(file_path: moved_path) },
      -> { SettingsService.set(:audiobookshelf_url, "http://127.0.0.1:9") && SettingsService.set(:audiobookshelf_api_key, "local-test-key") }
    ]
    LibraryPlatformClient.stub(:delete_item_by_path, ->(path) { platform_calls << path }) do
      changes.each do |change|
        Request.stub(:remove_download_client_jobs!, ->(_jobs) { change.call }) do
          [ true, false ].each do |delete_files|
            Book.where(id: @ebook.id).update_all(file_path: @epub_path)
            SettingsService.set(:audiobookshelf_api_key, "")
            assert_equal({ "error" => "cannot_remove", "message" => CHANGED }, remove(delete_files: delete_files))
            assert_response :conflict
          end
        end
      end
    end
    assert File.exist?(@epub_path)
    assert File.exist?(moved_path)
    assert_empty platform_calls
    assert Book.exists?(@ebook.id)
    assert_not ActivityLog.where(action: "book.deleted", trackable_id: @ebook.id).exists?
  end

  test "a file replaced at the same path, or a platform moved to another server, after the page was read is refused" do
    as(@admin)
    revision = management.fetch("revision")
    File.rename(@epub_path, "#{@epub_path}.aside")
    write_consumer_epub(@epub_path, chapter: "A different book at the same name.")
    assert_equal({ "error" => "library_changed", "message" => CHANGED }, remove(delete_files: true, revision: revision))
    assert_response :conflict
    assert File.exist?(@epub_path)
    assert File.exist?("#{@epub_path}.aside")

    SettingsService.set(:audiobookshelf_url, "http://127.0.0.1:9")
    SettingsService.set(:audiobookshelf_api_key, "local-test-key")
    revision = management.fetch("revision")
    SettingsService.set(:audiobookshelf_url, "http://127.0.0.2:9")
    assert_equal({ "error" => "library_changed", "message" => CHANGED }, remove(delete_files: true, revision: revision))
    assert Book.exists?(@ebook.id)
  end

  test "what changes while download-client jobs are being stopped decides whether anything is removed" do
    Request.create!(book: @ebook, user: @member, status: :completed)
    as(@admin)
    revision = -> { management.fetch("revision") }
    outcomes = {
      "a request added" => [ -> { Request.create!(book: @ebook, user: @member, status: :pending) }, "cannot_remove", :conflict ],
      "the file replaced in place" => [ -> { File.rename(@epub_path, "#{@epub_path}.aside") && write_consumer_epub(@epub_path) }, "cannot_remove", :conflict ],
      "the administrator demoted" => [ -> { @admin.update_column(:role, User.roles.fetch("user")) }, "not_found", :not_found ],
      "the session signed out" => [ -> { Session.where(user: @admin).delete_all }, "signed_out", :unauthorized ]
    }
    outcomes.each do |name, (change, error, status)|
      as(@admin)
      Request.where(book: @ebook, status: :pending).delete_all
      expected = revision.call
      Request.stub(:remove_download_client_jobs!, ->(_jobs) { change.call }) do
        assert_no_difference "Book.count", name do
          assert_equal error, remove(delete_files: true, revision: expected).fetch("error"), name
        end
      end
      assert_response status, name
      assert File.exist?(@epub_path), name
      @admin.update_column(:role, User.roles.fetch("admin"))
      FileUtils.rm_f("#{@epub_path}.aside")
    end
    assert_not ActivityLog.where(action: "book.deleted", trackable_id: @ebook.id).exists?
  end

  test "two removals confirmed from the same reading admit only the first, even when clean-up touches the book" do
    request = Request.create!(book: @ebook, user: @member, status: :failed)
    download = request.downloads.create!(name: "Stopped direct", status: :failed, download_type: "direct", direct_reservation_token: "stopped")
    @ebook.update_columns(acquisition_reservation_token: "stopped", acquisition_reservation_owner_type: "Download", acquisition_reservation_owner_id: download.id)
    as(@admin)
    revision = management.fetch("revision")
    same_reading = WebPreview::LibraryManagement.facts(@ebook)
    second = nil
    competing = ->(_jobs) { second = WebPreview::LibraryManagement.claim!(same_reading) if second.nil? }
    Request.stub(:remove_download_client_jobs!, competing) do
      assert_equal({ "id" => @ebook.id.to_s, "files_deleted" => true }, remove(delete_files: true, revision: revision).fetch("removed"))
    end
    assert_response :success
    assert_equal false, second
    assert_not Book.exists?(@ebook.id)
    assert_not File.exist?(@epub_path)
    assert_equal({ "error" => "not_found" }, remove(delete_files: false, revision: revision))
  end

  test "a removal confirmed while another removal already holds the book is refused before clean-up" do
    as(@admin)
    revision = management.fetch("revision")
    WebPreview::LibraryManagement.claim!(WebPreview::LibraryManagement.facts(@ebook))
    cleaned = false
    Request.stub(:remove_download_client_jobs!, ->(_jobs) { cleaned = true }) do
      assert_equal({ "error" => "library_changed", "message" => CHANGED }, remove(delete_files: false, revision: revision))
    end
    assert_not cleaned
    assert Book.exists?(@ebook.id)
  end

  test "retry whose session ends while it waits for the lock is signed out and changes nothing" do
    request, download = failed_post_processing
    as(@admin)
    original = WebPreview::LibraryManagement.method(:new)
    ends = lambda do |book|
      Session.where(user: @admin).delete_all
      original.call(book)
    end
    WebPreview::LibraryManagement.stub(:new, ends) do
      assert_no_enqueued_jobs { assert_equal({ "error" => "signed_out" }, retry_post_processing) }
    end
    assert_response :unauthorized
    assert request.reload.attention_needed?
    assert_equal "failed-owner", download.reload.post_processing_job_id
  end

  test "a removal whose book another administrator removed during client clean-up is not found" do
    as(@admin)
    Request.create!(book: @ebook, user: @member, status: :completed)
    expected = management.fetch("revision")
    other_removal = false
    gone = lambda do |_jobs|
      next if other_removal

      other_removal = true
      Book.find(@ebook.id).remove_from_library_as_admin!(delete_files: false, user: @admin)
    end
    Request.stub(:remove_download_client_jobs!, gone) do
      assert_equal({ "error" => "not_found" }, remove(delete_files: true, revision: expected))
    end
    assert_response :not_found
    assert File.exist?(@epub_path)
  end

  test "a second removal of the same reading is not found and a forged revision is refused" do
    as(@admin)
    revision = management.fetch("revision")
    assert_equal({ "error" => "library_changed", "message" => CHANGED }, remove(delete_files: false, revision: revision.reverse))
    assert Book.exists?(@ebook.id)
    remove(delete_files: false, revision: revision)
    assert_response :success
    assert_equal({ "error" => "not_found" }, remove(delete_files: true, revision: revision))
    assert_response :not_found
  end

  test "malformed choices are refused without touching the book" do
    as(@admin)
    revision = management.fetch("revision")
    [ { expected_revision: revision, delete_files: "1" }, { expected_revision: revision }, { delete_files: true },
      { expected_revision: [ revision ], delete_files: true }, { expected_revision: revision, delete_files: nil } ].each do |body|
      post web_preview_api_library_remove_path(@ebook), params: body, headers: account_headers(@admin), as: :json
      assert_response :bad_request, body.inspect
      assert_equal({ "error" => "invalid_request" }, response.parsed_body)
    end
    assert Book.exists?(@ebook.id)
    assert File.exist?(@epub_path)
  end

  test "another account, a demoted administrator, a missing token and a signed-out session change nothing" do
    as(@admin)
    revision = management.fetch("revision")
    assert_equal({ "error" => "account_changed" }, remove(delete_files: true, revision: revision, headers: account_headers(@member)))
    assert_response :unauthorized

    with_forgery_protection do
      remove(delete_files: true, revision: revision)
      assert_response :unprocessable_entity
      assert_equal({ "error" => "invalid_csrf" }, response.parsed_body)
    end

    @admin.update!(role: :user)
    assert_equal({ "error" => "not_found" }, remove(delete_files: true, revision: revision))
    assert_response :not_found
    assert_not detail.key?("management")
    @admin.update!(role: :admin)

    sign_out
    remove(delete_files: true, revision: revision)
    assert_response :unauthorized
    assert_equal({ "error" => "signed_out" }, response.parsed_body)
    assert Book.exists?(@ebook.id)
    assert File.exist?(@epub_path)
  end

  test "an administrator demoted while the removal is admitted changes nothing" do
    as(@admin)
    revision = management.fetch("revision")
    original = Book.method(:acquired)
    demote = lambda do
      @admin.update_column(:role, User.roles.fetch("user"))
      original.call
    end
    Book.stub(:acquired, demote) do
      assert_equal({ "error" => "not_found" }, remove(delete_files: true, revision: revision))
    end
    assert_response :not_found
    assert Book.exists?(@ebook.id)
    assert File.exist?(@epub_path)
  end
end
