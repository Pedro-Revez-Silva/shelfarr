ENV["RAILS_ENV"] ||= "test"
require_relative "../config/boot"
require "webmock/minitest"
require_relative "../config/environment"
require "rails/test_help"
require "minitest/mock"
require "mutant/minitest/coverage"
require_relative "test_helpers/session_test_helper"
require_relative "test_helpers/synthetic_library_modes_test_helper"
require_relative "test_helpers/hardcover_test_helper"
require_relative "test_helpers/release_channel_test_helper"
require_relative "support/vcr_setup"

# Resolve hostnames to a fixed public test address instead of doing real DNS
# lookups. Tests for OutboundUrlGuard itself swap the resolver as needed.
OutboundUrlGuard.resolver = ->(host) { [ "203.0.113.10" ] }

module ActiveSupport
  class TestCase
    parallelize(workers: :number_of_processors)

    if ENV["COVERAGE"]
      parallelize_setup do |worker|
        SimpleCov.command_name "#{SimpleCov.command_name}-#{worker}"
      end

      parallelize_teardown do |_worker|
        SimpleCov.result
      end
    end

    fixtures :all

    include VCRHelper
    include ReleaseChannelTestHelper

    setup do
      @kobo_kepub_cache_env = ENV["KOBO_KEPUB_CACHE_PATH"]
      ENV["KOBO_KEPUB_CACHE_PATH"] = File.join(Dir.tmpdir, "kobo-kepub-#{Process.pid}-#{SecureRandom.hex(8)}")
    end

    teardown do
      FileUtils.rm_rf(ENV["KOBO_KEPUB_CACHE_PATH"]) if ENV["KOBO_KEPUB_CACHE_PATH"].to_s.include?("kobo-kepub-")
      ENV["KOBO_KEPUB_CACHE_PATH"] = @kobo_kepub_cache_env
    end

    teardown do
      Thread.current.keys.grep(/\Aturbo-refresh-debouncer-/).each { |key| Thread.current[key]&.wait }
    end

    def stub_qbittorrent_connection(url, session_id: "test_session_id")
      stub_request(:post, "#{url}/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=#{session_id}; path=/" },
          body: "Ok."
        )

      stub_request(:get, "#{url}/api/v2/app/version")
        .to_return(status: 200, body: "v4.6.0")

      stub_request(:get, "#{url}/api/v2/app/webapiVersion")
        .to_return(status: 200, body: "2.8.3")

      stub_request(:post, "#{url}/api/v2/torrents/createCategory")
        .to_return(status: 409)

      stub_request(:get, "#{url}/api/v2/app/preferences")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "save_path" => "/downloads" }.to_json
        )

      stub_request(:get, "#{url}/api/v2/torrents/categories")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {}.to_json
        )
    end

    def with_env(overrides)
      original = overrides.each_key.to_h { |key| [ key, ENV.key?(key) ? ENV[key] : :__unset__ ] }

      overrides.each do |key, value|
        value.nil? ? ENV.delete(key) : ENV[key] = value
      end

      yield
    ensure
      original&.each do |key, value|
        value == :__unset__ ? ENV.delete(key) : ENV[key] = value
      end
    end

    def clear_settings_env!
      @settings_env_backup = ENV.to_h.select { |key, _| key.start_with?(SettingsService::ENV_OVERRIDE_PREFIX) }
      @settings_env_backup.each_key { |key| ENV.delete(key) }
    end

    def restore_settings_env!
      return unless defined?(@settings_env_backup) && @settings_env_backup

      ENV.delete_if { |key, _| key.start_with?(SettingsService::ENV_OVERRIDE_PREFIX) }
      @settings_env_backup.each { |key, value| ENV[key] = value }
      @settings_env_backup = nil
    end
  end
end
