# frozen_string_literal: true

require "test_helper"

class UpdateCheckerServiceTest < ActiveSupport::TestCase
  GITHUB_REPO_API = "https://api.github.com/repos/Pedro-Revez-Silva/shelfarr"

  setup do
    use_release_channel("stable")
    @original_repo = SettingsService.get(:github_repo)
    SettingsService.set(:github_repo, "Pedro-Revez-Silva/shelfarr")
    UpdateCheckerService.clear_cache
    UpdateCheckerService.instance_variable_set(:@connection, nil)
  end

  teardown do
    SettingsService.set(:github_repo, @original_repo || "Pedro-Revez-Silva/shelfarr")
    UpdateCheckerService.clear_cache
    UpdateCheckerService.instance_variable_set(:@connection, nil)
  end

  test "a stable server is offered the newest stable build of its own line only" do
    VCR.turned_off do
      stub_server_tags("v2-2026.11.09.1", "v2-2026.11.16.1-beta", "v2026.11.23.1", "v2026.11.30.1-beta", "v2-2026.11.12.1")
      stub_release_by_tag(release("2026.11.12.1"))

      UpdateCheckerService.stub(:current_version, "2026.11.09.1") do
        result = UpdateCheckerService.check(force: true)

        assert result.update_available?
        assert_equal "2026.11.12.1", result.latest_version
        assert_equal "https://github.com/Pedro-Revez-Silva/shelfarr/releases/tag/v2-2026.11.12.1", result.release_url
      end
      assert_requested :get, "#{GITHUB_REPO_API}/git/matching-refs/tags/v2-", times: 1
      assert_requested :get, %r{\A#{Regexp.escape(GITHUB_REPO_API)}/releases/tags/}, times: 1
      assert_not_requested :get, "#{GITHUB_REPO_API}/releases/latest"
    end
  end

  test "a stable server is never offered a beta build or a stable tag published as a prerelease" do
    VCR.turned_off do
      stub_server_tags("v2-2026.11.16.1-beta", "v2-2026.11.12.1", "v2-2026.11.09.1")
      stub_release_by_tag(release("2026.11.12.1", prerelease: true))
      stub_release_by_tag(release("2026.11.09.1"))

      UpdateCheckerService.stub(:current_version, "2026.11.09.1") do
        result = UpdateCheckerService.check(force: true)

        assert_not result.update_available?
        assert_equal "2026.11.09.1", result.latest_version
      end
      assert_not_requested :get, "#{GITHUB_REPO_API}/releases/tags/v2-2026.11.16.1-beta"
    end
  end

  test "a server is never offered a Shelfarr 1.x, Android or other tag even when it is newer" do
    %w[stable beta].each do |channel|
      use_release_channel(channel)
      VCR.turned_off do
        WebMock.reset!
        stub_server_tags("v2026.12.07.1", "v2026.12.08.1-beta", "android-release-v2026.12.8.1", "v2-android-release-v2026.12.8.1",
          "v2-2026.12.09.1-rc", "v3-2026.12.09.1", "v2-v2026.12.09.1")

        UpdateCheckerService.stub(:current_version, "2026.11.01.1-beta") do
          result = UpdateCheckerService.check(force: true)

          assert_not result.update_available?, channel
          assert_nil result.latest_version, channel
          assert_equal "No releases found", result.latest_message, channel
        end
        assert_not_requested :get, %r{\A#{Regexp.escape(GITHUB_REPO_API)}/releases}
      end
    end
  end

  test "a release whose tag does not match the build it was looked up for is ignored" do
    VCR.turned_off do
      stub_server_tags("v2-2026.11.12.1", "v2-2026.11.09.1")
      stub_release_lookup("v2-2026.11.12.1", status: 200, body: release("2026.11.12.1").merge("tag_name" => "v2026.11.12.1"))
      stub_release_by_tag(release("2026.11.09.1"))

      UpdateCheckerService.stub(:current_version, "2026.11.01.1") do
        assert_equal "2026.11.09.1", UpdateCheckerService.check(force: true).latest_version
      end
    end
  end

  test "a beta server is offered the highest beta or stable build wherever GitHub lists its tag" do
    use_release_channel("beta")
    VCR.turned_off do
      older = (1..1200).map { |number| "v2-2025.#{format('%02d', number % 12 + 1)}.#{format('%02d', number % 28 + 1)}.#{number}" }
      stub_server_tags("v2-2026.11.16.1-beta", *older, "v2-2026.11.30.1-rc", "v2-2026.12.01.1-beta-beta", "v2-2026.11.09.1",
        "v2-2026.11.23.1", "v2026.12.07.1")
      stub_release_by_tag(release("2026.11.23.1"))

      UpdateCheckerService.stub(:current_version, "2026.11.16.1-beta") do
        result = UpdateCheckerService.check(force: true)

        assert result.update_available?
        assert_equal "2026.11.23.1", result.latest_version
        assert_equal "https://github.com/Pedro-Revez-Silva/shelfarr/releases/tag/v2-2026.11.23.1", result.release_url
      end
      assert_requested :get, "#{GITHUB_REPO_API}/git/matching-refs/tags/v2-", times: 1
      assert_requested :get, %r{\A#{Regexp.escape(GITHUB_REPO_API)}/releases/tags/}, times: 1
    end
  end

  test "a beta server is offered a newer beta build than any stable one" do
    use_release_channel("beta")
    VCR.turned_off do
      stub_server_tags("v2-2026.11.01.1-beta", "v2-2026.11.09.1", "v2-2026.11.12.1-beta")
      stub_release_by_tag(release("2026.11.12.1-beta", prerelease: true))

      UpdateCheckerService.stub(:current_version, "2026.11.01.1-beta") do
        result = UpdateCheckerService.check(force: true)

        assert result.update_available?
        assert_equal "2026.11.12.1-beta", result.latest_version
      end
    end
  end

  test "a beta server skips newer tags without a published release and is offered the newest published build" do
    use_release_channel("beta")
    VCR.turned_off do
      stub_server_tags("v2-2026.11.01.1-beta", "v2-2026.11.09.1", "v2-2026.11.12.1-beta", "v2-2026.11.13.1-beta", "v2-2026.11.14.1-beta")
      stub_release_lookup("v2-2026.11.14.1-beta", status: 200, body: release("2026.11.14.1-beta", prerelease: true, draft: true))
      stub_release_lookup("v2-2026.11.13.1-beta", status: 404, body: { message: "Not Found" })
      stub_release_by_tag(release("2026.11.12.1-beta", prerelease: true))

      UpdateCheckerService.stub(:current_version, "2026.11.01.1-beta") do
        result = UpdateCheckerService.check(force: true)

        assert result.update_available?
        assert_equal "2026.11.12.1-beta", result.latest_version
      end
      assert_not_requested :get, "#{GITHUB_REPO_API}/releases/tags/v2-2026.11.09.1"
    end
  end

  test "a beta server is up to date when only unpublished tags are newer than its own release" do
    use_release_channel("beta")
    VCR.turned_off do
      stub_server_tags("v2-2026.11.09.1", "v2-2026.11.12.1-beta", "v2-2026.11.13.1-beta")
      stub_release_lookup("v2-2026.11.13.1-beta", status: 404, body: { message: "Not Found" })
      stub_release_by_tag(release("2026.11.12.1-beta", prerelease: true))

      UpdateCheckerService.stub(:current_version, "2026.11.12.1-beta") do
        result = UpdateCheckerService.check(force: true)

        assert_not result.update_available?
        assert_equal "2026.11.12.1-beta", result.latest_version
      end
    end
  end

  test "a server reports discovery it could not finish instead of an update result" do
    use_release_channel("beta")
    VCR.turned_off do
      {
        "Could not list release tags (HTTP 403)" => -> { stub_request(:get, "#{GITHUB_REPO_API}/git/matching-refs/tags/v2-").to_return(status: 403, body: "{}") },
        "Could not read release v2-2026.11.12.1-beta (HTTP 500)" => lambda {
          stub_server_tags("v2-2026.11.09.1", "v2-2026.11.12.1-beta")
          stub_release_lookup("v2-2026.11.12.1-beta", status: 500, body: { message: "Server Error" })
        },
        "None of the newest 20 release tags has a published release" => lambda {
          tags = (1..21).map { |day| "v2-2026.12.#{format('%02d', day)}.1-beta" }
          stub_server_tags(*tags)
          tags.each { |tag| stub_release_lookup(tag, status: 404, body: { message: "Not Found" }) }
        }
      }.each do |message, stub_github|
        WebMock.reset!
        stub_github.call

        UpdateCheckerService.stub(:current_version, "2026.11.01.1-beta") do
          result = UpdateCheckerService.check(force: true)

          assert_not result.update_available?, message
          assert_nil result.latest_version, message
          assert_equal message, result.latest_message
        end
      end
    end
  end

  test "a beta server already on the newest build has no update" do
    use_release_channel("beta")
    VCR.turned_off do
      stub_server_tags("v2-2026.11.16.2-beta", "v2-2026.11.16.1-beta", "v2-2026.11.09.1")
      stub_release_by_tag(release("2026.11.16.2-beta", prerelease: true))

      UpdateCheckerService.stub(:current_version, "2026.11.16.2-beta") do
        result = UpdateCheckerService.check(force: true)

        assert_not result.update_available?
        assert_equal "2026.11.16.2-beta", result.latest_version
      end
    end
  end

  test "a calendar release supersedes a legacy semantic version" do
    VCR.turned_off do
      stub_server_tags("v2-2026.08.03.1")
      stub_release_by_tag(release("2026.08.03.1", name: "Shelfarr 2.0 (build 2026.08.03.1)", date: "2026-08-03T10:00:00Z"))

      UpdateCheckerService.stub(:current_version, "0.39.4") do
        result = UpdateCheckerService.check(force: true)

        assert result.update_available?
        assert_equal "0.39.4", result.current_version
        assert_equal "2026.08.03.1", result.latest_version
        assert_equal "Shelfarr 2.0 (build 2026.08.03.1)", result.latest_message
        assert_equal Time.parse("2026-08-03T10:00:00Z"), result.latest_date
      end
    end
  end

  test "compares calendar releases by date and release number" do
    VCR.turned_off do
      stub_server_tags("v2-2026.08.03.2", "v2-2026.08.03.1")
      stub_release_by_tag(release("2026.08.03.2"))

      UpdateCheckerService.stub(:current_version, "2026.08.03.1") do
        result = UpdateCheckerService.check(force: true)

        assert result.update_available?
        assert_equal "2026.08.03.2", result.latest_version
      end
    end
  end

  test "no update when the current build is newer than every published one" do
    VCR.turned_off do
      stub_server_tags("v2-2026.08.03.1")

      UpdateCheckerService.stub(:current_version, "2026.09.01.1") do
        result = UpdateCheckerService.check(force: true)

        assert_not result.update_available?
        assert_equal "No releases found", result.latest_message
      end
      assert_not_requested :get, %r{\A#{Regexp.escape(GITHUB_REPO_API)}/releases/tags/}
    end
  end

  test "no update when current version is blank" do
    UpdateCheckerService.stub(:current_version, nil) do
      result = UpdateCheckerService.check(force: true)

      assert_not result.update_available?
      assert_equal "Version not available", result.latest_message
    end
  end

  test "no update when github repo is not configured" do
    SettingsService.set(:github_repo, "")

    UpdateCheckerService.stub(:current_version, "0.1.0") do
      result = UpdateCheckerService.check(force: true)

      assert_not result.update_available?
      assert_equal "GitHub repo not configured", result.latest_message
    end
  end

  test "no update when no releases exist" do
    VCR.turned_off do
      stub_server_tags

      UpdateCheckerService.stub(:current_version, "2026.08.03.1") do
        result = UpdateCheckerService.check(force: true)

        assert_not result.update_available?
        assert_equal "No releases found", result.latest_message
      end
    end
  end

  test "caches result" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    VCR.turned_off do
      stub_server_tags("v2-2026.08.03.2")
      stub_release_by_tag(release("2026.08.03.2"))

      UpdateCheckerService.stub(:current_version, "2026.08.03.1") do
        UpdateCheckerService.check(force: true)
      end

      cached = UpdateCheckerService.stub(:current_version, "2026.08.03.1") { UpdateCheckerService.cached_result }

      assert_not_nil cached
      assert_equal "2026.08.03.1", cached.current_version
      assert_equal "2026.08.03.2", cached.latest_version
    end
  ensure
    Rails.cache = original_cache
  end

  test "does not reuse cached result from a previous app version" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    VCR.turned_off do
      stub_server_tags("v2-2026.08.03.2")
      stub_release_by_tag(release("2026.08.03.2"))

      UpdateCheckerService.stub(:current_version, "2026.08.03.1") do
        stale_result = UpdateCheckerService.check(force: true)

        assert stale_result.update_available?
        assert_equal "2026.08.03.1", stale_result.current_version
      end

      UpdateCheckerService.stub(:current_version, "2026.08.03.2") do
        fresh_result = UpdateCheckerService.check

        assert_not fresh_result.update_available?
        assert_equal "2026.08.03.2", fresh_result.current_version
        assert_equal "2026.08.03.2", fresh_result.latest_version
      end
    end
  ensure
    Rails.cache = original_cache
  end

  test "a cached result belongs to one release line and channel" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    keys = %w[stable beta].map do |channel|
      use_release_channel(channel)
      UpdateCheckerService.send(:cache_key_for, "2026.08.03.1")
    end

    assert_equal [ "shelfarr:update_check:v2:stable:2026.08.03.1", "shelfarr:update_check:v2:beta:2026.08.03.1" ], keys
  ensure
    Rails.cache = original_cache
  end

  test "cached_result ignores entries from older app versions" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    stale_result = UpdateCheckerService::Result.new(
      update_available: true,
      current_version: "0.5.0",
      latest_version: "0.5.1",
      latest_message: "v0.5.1",
      latest_date: Time.parse("2026-02-28T18:53:10Z"),
      release_url: "https://github.com/Pedro-Revez-Silva/shelfarr/releases/tag/v0.5.1"
    )

    Rails.cache.write(UpdateCheckerService.send(:cache_key_for, "0.5.0"), stale_result)

    UpdateCheckerService.stub(:current_version, "0.5.1") do
      assert_nil UpdateCheckerService.cached_result
    end
  ensure
    Rails.cache = original_cache
  end

  test "reads version from VERSION file" do
    result = UpdateCheckerService.send(:current_version)
    assert_equal "0.1.0", result
  end

  private

  def release(version, prerelease: false, draft: false, name: nil, date: "2026-11-16T10:00:00Z")
    {
      "tag_name" => "v2-#{version}",
      "name" => name || "v2-#{version}",
      "draft" => draft,
      "prerelease" => prerelease,
      "published_at" => date,
      "html_url" => "https://github.com/Pedro-Revez-Silva/shelfarr/releases/tag/v2-#{version}"
    }
  end

  def stub_server_tags(*tags)
    refs = tags.map { |tag| { "ref" => "refs/tags/#{tag}", "object" => { "type" => "commit", "sha" => "0" * 40 } } }
    stub_request(:get, "#{GITHUB_REPO_API}/git/matching-refs/tags/v2-")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: refs.to_json)
  end

  def stub_release_by_tag(release)
    stub_release_lookup(release.fetch("tag_name"), status: 200, body: release)
  end

  def stub_release_lookup(tag, status:, body:)
    stub_request(:get, "#{GITHUB_REPO_API}/releases/tags/#{tag}")
      .to_return(status: status, headers: { "Content-Type" => "application/json" }, body: body.to_json)
  end
end
