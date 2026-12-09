# frozen_string_literal: true

require "test_helper"

class ReleaseChannelTest < ActiveSupport::TestCase
  V2 = "series: \"2.0\"\nbranch: v2\n"

  setup do
    @root = Dir.mktmpdir("release-channel")
    FileUtils.mkdir_p(File.join(@root, "config"))
  end

  teardown do
    FileUtils.remove_entry(@root)
  end

  test "this source tree is the Shelfarr 2.0 line on the v2 branch and the server keeps using it" do
    channel = Shelfarr::ReleaseChannel.load(Rails.root)

    assert_includes Shelfarr::ReleaseChannel::NAMES, channel.name
    assert_equal [ "2.0", "v2" ], [ channel.series, channel.branch ]
    assert_equal [ channel.name, channel.series, channel.branch ],
      [ Shelfarr::ReleaseChannel.current.name, Shelfarr::ReleaseChannel.current.series, Shelfarr::ReleaseChannel.current.branch ]
    assert_same Shelfarr::ReleaseChannel.current, Shelfarr::ReleaseChannel.current
  end

  test "the Compose example pulls this line's paired packages at its channel tag" do
    channel = Shelfarr::ReleaseChannel.load(Rails.root)
    services = YAML.safe_load_file(Rails.root.join("docker-compose.example.yml"), aliases: true).fetch("services")
    selector = "${SHELFARR_VERSION:-#{channel.image_channel_tag}}"

    assert_equal "#{channel.image_name('Pedro-Revez-Silva/shelfarr')}:#{selector}", services.dig("shelfarr", "image")
    assert_equal "#{channel.companion_image_name('Pedro-Revez-Silva/shelfarr')}:#{selector}", services.dig("shelfarr-libation", "image")
  end

  test "stable and beta builds of the same calendar number" do
    stable = write_channel("channel: stable\n#{V2}")
    beta = write_channel("channel: beta\n#{V2}")

    assert_equal [ "Shelfarr 2.0", "latest", "2026.11.16.1", "v2-2026.11.16.1" ],
      [ stable.label, stable.image_channel_tag, stable.version_for("2026.11.16.1"), stable.tag_for("2026.11.16.1") ]
    assert_equal [ "Shelfarr 2.0 Beta", "beta", "2026.11.16.1-beta", "v2-2026.11.16.1-beta" ],
      [ beta.label, beta.image_channel_tag, beta.version_for("2026.11.16.1"), beta.tag_for("2026.11.16.1-beta") ]
    assert_operator Gem::Version.new("2026.11.16.1-beta"), :<, Gem::Version.new("2026.11.16.1")
    assert_operator Gem::Version.new("2026.11.16.1-beta"), :>, Gem::Version.new("2026.11.09.1")
  end

  test "both channels publish to packages separate from the Shelfarr 1.x images" do
    [ write_channel("channel: stable\n#{V2}"), write_channel("channel: beta\n#{V2}") ].each do |channel|
      assert_equal [ "-v2", "v2-" ], [ channel.package_suffix, channel.tag_prefix ]
      assert_equal "ghcr.io/pedro-revez-silva/shelfarr-v2", channel.image_name("Pedro-Revez-Silva/shelfarr")
      assert_equal "ghcr.io/pedro-revez-silva/shelfarr-v2-libation", channel.companion_image_name("Pedro-Revez-Silva/shelfarr")
      assert_not_equal "ghcr.io/pedro-revez-silva/shelfarr", channel.image_name("Pedro-Revez-Silva/shelfarr")
    end
  end

  test "a malformed repository never becomes an image name" do
    channel = write_channel("channel: beta\n#{V2}")

    [ nil, "", "shelfarr", "owner/name/extra", "owner/na me", "owner/name\n" ].each do |repository|
      assert_raises(Shelfarr::ReleaseChannel::Invalid, repository.inspect) { channel.image_name(repository) }
      assert_raises(Shelfarr::ReleaseChannel::Invalid, repository.inspect) { channel.companion_image_name(repository) }
      assert_equal "Pedro-Revez-Silva/shelfarr", Shelfarr::ReleaseChannel.repository_or_default(repository)
    end
    assert_equal "example/fork", Shelfarr::ReleaseChannel.repository_or_default("example/fork")
  end

  test "anything but a known channel, a 2.0 or later series and its own branch is refused" do
    [
      "channel: nightly\n#{V2}",
      "channel: Beta\n#{V2}",
      "channel: \n#{V2}",
      "channel: beta\nseries: 2.0\nbranch: v2\n",
      "channel: beta\nseries: \"two\"\nbranch: v2\n",
      "channel: beta\nseries: \"1.0\"\nbranch: v1\n",
      "channel: beta\nseries: \"1.0\"\nbranch: main\n",
      "channel: beta\nseries: \"2.0\"\nbranch: main\n",
      "channel: beta\nseries: \"2.0\"\nbranch: v3\n",
      "channel: beta\nseries: \"3.0\"\nbranch: v2\n",
      "channel: beta\nseries: \"2.0\"\n",
      "channel: beta\nbranch: v2\n",
      "channel: beta\n#{V2}latest: true\n",
      "- beta\n",
      "channel: [beta\n"
    ].each do |source|
      assert_raises(Shelfarr::ReleaseChannel::Invalid, source) { write_channel(source) }
    end
    File.delete(File.join(@root, Shelfarr::ReleaseChannel::SOURCE))
    assert_raises(Shelfarr::ReleaseChannel::Invalid) { Shelfarr::ReleaseChannel.load(@root) }
  end

  test "only calendar build numbers become published versions and tags" do
    beta = Shelfarr::ReleaseChannel.new(name: "beta", series: "2.0", branch: "v2")

    %w[0.1.0 2026.11.16 dev-a29a403 2026.11.16.1-rc 2026.99.99.1 2026.02.30.1 2026.00.10.1].each do |version|
      assert_raises(Shelfarr::ReleaseChannel::Invalid, version) { beta.version_for(version) }
      assert_raises(Shelfarr::ReleaseChannel::Invalid, version) { beta.tag_for(version) }
    end
    assert Shelfarr::ReleaseChannel.published_version?("2026.11.16.1")
    assert Shelfarr::ReleaseChannel.beta_version?("2026.11.16.1-beta")
    assert_not Shelfarr::ReleaseChannel.beta_version?("2026.11.16.1")
    assert_not Shelfarr::ReleaseChannel.published_version?("android-release-v2026.11.8.1")
    assert Shelfarr::ReleaseChannel.published_version?("2028.02.29.1-beta")
    %w[2026.99.99.1 2026.99.99.1-beta 2026.02.29.1].each do |version|
      assert_not Shelfarr::ReleaseChannel.published_version?(version), version
    end
  end

  test "only this line's tags name a release, so Shelfarr 1.x and app tags are never read as one" do
    beta = Shelfarr::ReleaseChannel.new(name: "beta", series: "2.0", branch: "v2")

    assert_equal "2026.11.16.1", beta.release_version_from_tag("v2-2026.11.16.1")
    assert_equal "2026.11.16.1-beta", beta.release_version_from_tag("v2-2026.11.16.1-beta")
    [
      "v2026.11.16.1", "v2026.11.16.1-beta", "2026.11.16.1", "v2-2026.11.16.1-rc", "v2-2026.11.16.1-beta-beta",
      "v3-2026.11.16.1", "v2-v2026.11.16.1", "android-release-v2026.11.8.1", "android-catalog-v1", "v2-", nil,
      "v2-2026.99.99.1", "v2-2026.13.01.1-beta"
    ].each do |tag|
      assert_nil beta.release_version_from_tag(tag), tag.inspect
    end
  end

  test "a stable server is offered stable builds only and a beta server both" do
    stable = Shelfarr::ReleaseChannel.new(name: "stable", series: "2.0", branch: "v2")
    beta = Shelfarr::ReleaseChannel.new(name: "beta", series: "2.0", branch: "v2")

    assert stable.offers?("2026.11.16.1")
    assert_not stable.offers?("2026.11.16.1-beta")
    assert beta.offers?("2026.11.16.1")
    assert beta.offers?("2026.11.16.1-beta")
    assert_not beta.offers?("0.1.0")
  end

  private

  def write_channel(source)
    File.write(File.join(@root, Shelfarr::ReleaseChannel::SOURCE), source)
    Shelfarr::ReleaseChannel.load(@root)
  end
end
