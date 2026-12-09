# frozen_string_literal: true

require "date"
require "open3"
require_relative "release_channel"

module Shelfarr
  class ReleasePlan
    class GitFailed < StandardError; end

    Result = Struct.new(:should_release, :channel, :branch, :image_name, :companion_image_name, :previous_tag, :head_sha,
      :version, :tag, :image_channel_tag, :prerelease, :make_latest, :title, keyword_init: true) do
      def to_github_output
        to_h.map { |key, value| "#{key}=#{value}" }.join("\n") + "\n"
      end
    end

    def initialize(root:, today:, repository:)
      @root = root.to_s
      @today = today
      @repository = repository
    end

    def call
      channel = ReleaseChannel.load(@root)
      packages = packages_for(channel)
      head_sha = git("rev-parse", "HEAD")
      previous_tag = latest_release_tag(channel)
      return skipped(channel, packages, previous_tag, head_sha) if previous_tag && unchanged_since?(previous_tag)

      version = channel.version_for("#{date_version}.#{next_build_number(channel)}")
      Result.new(
        should_release: true,
        channel: channel.name,
        **packages,
        previous_tag: previous_tag,
        head_sha: head_sha,
        version: version,
        tag: channel.tag_for(version),
        image_channel_tag: channel.image_channel_tag,
        prerelease: channel.beta?,
        make_latest: false,
        title: "#{channel.label} (build #{version})"
      )
    end

    private

    def packages_for(channel)
      {
        branch: channel.branch,
        image_name: channel.image_name(@repository),
        companion_image_name: channel.companion_image_name(@repository)
      }
    end

    def skipped(channel, packages, previous_tag, head_sha)
      Result.new(should_release: false, channel: channel.name, **packages, previous_tag: previous_tag, head_sha: head_sha,
        version: nil, tag: nil, image_channel_tag: nil, prerelease: nil, make_latest: nil, title: nil)
    end

    def date_version
      @today.strftime("%Y.%m.%d")
    end

    def next_build_number(channel)
      prefix = "#{channel.tag_prefix}#{date_version}."
      used = git("tag", "--list", "#{prefix}*").lines.filter_map do |line|
        tag = line.strip
        next unless channel.release_version_from_tag(tag)

        tag.delete_prefix(prefix).delete_suffix(ReleaseChannel::BETA_SUFFIX).to_i
      end
      (used.max || 0) + 1
    end

    def latest_release_tag(channel)
      pattern = "#{channel.tag_prefix}[0-9]*"
      exclusions = git("tag", "--list", pattern).lines.map(&:strip).reject { |tag| channel.release_version_from_tag(tag) }
        .flat_map { |tag| [ "--exclude", tag ] }
      output, status = capture_git("describe", "--tags", "--abbrev=0", "--match", pattern, *exclusions, "HEAD")
      status.success? ? output.strip : nil
    end

    def unchanged_since?(tag)
      output, status = capture_git("diff", "--quiet", tag, "HEAD", "--")
      return status.exitstatus.zero? if [ 0, 1 ].include?(status.exitstatus)

      raise GitFailed, "git diff failed: #{output.strip}"
    end

    def git(*arguments)
      output, status = capture_git(*arguments)
      raise GitFailed, "git #{arguments.first} failed: #{output.strip}" unless status.success?

      output.strip
    end

    def capture_git(*arguments)
      Open3.capture2e("git", *arguments, chdir: @root)
    end
  end
end
