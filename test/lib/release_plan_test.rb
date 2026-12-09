# frozen_string_literal: true

require "test_helper"
require "open3"

class ReleasePlanTest < ActiveSupport::TestCase
  TODAY = Date.new(2026, 12, 9)
  REPOSITORY = "Pedro-Revez-Silva/shelfarr"

  setup do
    @root = Dir.mktmpdir("release-plan")
    FileUtils.mkdir_p(File.join(@root, "config"))
    File.write(File.join(@root, "config/release_channel.yml"), "channel: beta\nseries: \"2.0\"\nbranch: v2\n")
    git("init", "--quiet", "--initial-branch", "v2")
    commit("first")
  end

  teardown do
    FileUtils.remove_entry(@root)
  end

  test "Shelfarr 1.x tags of the same day are never counted or used as the previous release" do
    %w[v2026.12.09.1 v2026.12.09.2-beta v2026.12.09.7].each { |tag| git("tag", tag) }
    commit("second")

    result = plan

    assert_equal [ true, nil, "2026.12.09.1-beta", "v2-2026.12.09.1-beta" ],
      [ result.should_release, result.previous_tag, result.version, result.tag ]
  end

  test "this line's builds of the same day are numbered after the highest one" do
    git("tag", "v2-2026.12.08.9-beta")
    commit("second")
    git("tag", "v2-2026.12.09.1-beta")
    commit("third")
    %w[v2-2026.12.09.3 v3-2026.12.09.5].each { |tag| git("tag", tag) }
    commit("fourth")

    result = plan

    assert_equal [ "v2-2026.12.09.3", "v2-2026.12.09.4-beta" ], [ result.previous_tag, result.tag ]
  end

  test "a malformed tag of this line never stands in for the previous release or build number" do
    git("tag", "v2-2026.12.09.9-beta")
    commit("second")
    %w[v2-2026.12.09.9-rc v2-2026.99.99.1 v2-2026.12.09.1000000 v2-2026.12.09.000042-beta].each { |tag| git("tag", tag) }

    result = plan

    assert_equal [ true, "v2-2026.12.09.9-beta", "v2-2026.12.09.10-beta" ],
      [ result.should_release, result.previous_tag, result.tag ]
  end

  test "a skipped plan still names this line's branch and packages and nothing to publish" do
    git("tag", "v2-2026.12.08.1-beta")

    result = plan

    assert_equal false, result.should_release
    assert_equal [ "v2", "ghcr.io/pedro-revez-silva/shelfarr-v2", "ghcr.io/pedro-revez-silva/shelfarr-v2-libation" ],
      [ result.branch, result.image_name, result.companion_image_name ]
    assert_nil result.tag
    assert_nil result.make_latest
  end

  test "a release plan never becomes GitHub's latest release" do
    %w[beta stable].each do |channel|
      File.write(File.join(@root, "config/release_channel.yml"), "channel: #{channel}\nseries: \"2.0\"\nbranch: v2\n")
      commit(channel)

      assert_equal false, plan.make_latest
    end
  end

  test "a missing or malformed repository stops the plan" do
    [ nil, "", "shelfarr", "owner/name/extra" ].each do |repository|
      assert_raises(Shelfarr::ReleaseChannel::Invalid, repository.inspect) do
        Shelfarr::ReleasePlan.new(root: @root, today: TODAY, repository: repository).call
      end
    end
  end

  private

  def plan
    Shelfarr::ReleasePlan.new(root: @root, today: TODAY, repository: REPOSITORY).call
  end

  def commit(message)
    File.write(File.join(@root, "CHANGE"), "#{message}\n")
    git("add", "--all")
    git("commit", "--quiet", "--message", message)
  end

  def git(*arguments)
    environment = {
      "GIT_CONFIG_GLOBAL" => File::NULL,
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_AUTHOR_NAME" => "Release Test",
      "GIT_AUTHOR_EMAIL" => "release-test@example.invalid",
      "GIT_COMMITTER_NAME" => "Release Test",
      "GIT_COMMITTER_EMAIL" => "release-test@example.invalid"
    }
    output, status = Open3.capture2e(environment, "git", *arguments, chdir: @root)
    assert status.success?, output
    output.strip
  end
end
