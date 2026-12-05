# frozen_string_literal: true

require "test_helper"

class WebPreview::BookHandoffTest < ActiveSupport::TestCase
  DETAILS = { work_id: "openlibrary:OL900W", title: "Middlemarch" }.freeze

  test "a hand-off the cache keeps returns a token for it" do
    assert_match WebPreview::BookHandoff::TOKEN, WebPreview::BookHandoff.store(user: users(:one), details: DETAILS)
  end

  test "a hand-off the cache refuses or fails to keep returns no token and says why in the log" do
    log = StringIO.new
    Rails.logger.stub(:warn, ->(message) { log.puts(message) }) do
      [ ->(*) { false }, ->(*) { raise IOError, "cache offline" } ].each do |write|
        Rails.cache.stub(:write, write) { assert_nil WebPreview::BookHandoff.store(user: users(:one), details: DETAILS) }
      end
    end
    assert_equal "[WebPreview::BookHandoff] Cache write failed: IOError\n", log.string
  end
end
