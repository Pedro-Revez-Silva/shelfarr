# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/git_source"
require_relative "../../volume/lib/scratch"

module Migration
  module Packaging
    class GitSourceTest < Minitest::Test
      def setup
        @previous_umask = File.umask(GitSource::RELEASE_UMASK)
        @scratch = Dir.mktmpdir("git-source-", Volume::Scratch.root)
        @repository = File.join(@scratch, "repository")
        FileUtils.mkdir_p(File.join(@repository, "bin"))
        File.write(File.join(@repository, "Gemfile"), "source 'https://rubygems.org'\n")
        File.write(File.join(@repository, "bin", "rails"), "#!/usr/bin/env ruby\n")
        File.chmod(0o755, File.join(@repository, "bin", "rails"))
        git("init", "--quiet")
        git("add", ".")
        git("-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "fixture")
      end

      def teardown
        FileUtils.rm_rf(@scratch)
        File.umask(@previous_umask)
      end

      def git(*arguments)
        GitSource.git(@repository, *arguments)
      end

      def export_under(umask)
        destination = File.join(@scratch, "export-#{umask.to_s(8)}")
        File.umask(umask)
        GitSource.export(@repository, git("rev-parse", "HEAD"), destination)
        File.umask(GitSource::RELEASE_UMASK)
        [ ".", "Gemfile", "bin", "bin/rails" ].to_h { |name| [ name, File.stat(File.join(destination, name)).mode & 0o7777 ] }
      end

      def test_an_export_has_the_modes_of_a_release_checkout_whatever_the_host_umask
        [ 0o022, 0o077, 0o477, 0o177 ].each do |umask|
          assert_equal({ "." => 0o755, "Gemfile" => 0o644, "bin" => 0o755, "bin/rails" => 0o755 }, export_under(umask), format("umask %04o", umask))
        end
      end

      def test_git_ignores_a_repository_named_by_the_caller_environment
        outside = File.join(@scratch, "outside")
        FileUtils.mkdir_p(outside)
        Open3.capture2e("git", "-C", outside, "init", "--quiet")
        head = git("rev-parse", "HEAD")
        previous = ENV.to_h.slice("GIT_DIR", "GIT_WORK_TREE")
        ENV["GIT_DIR"] = File.join(outside, ".git")
        ENV["GIT_WORK_TREE"] = outside
        begin
          assert_equal head, git("rev-parse", "HEAD")
          assert_equal File.join(@repository, ".git"), File.expand_path(git("rev-parse", "--git-dir"), @repository)
        ensure
          %w[GIT_DIR GIT_WORK_TREE].each { |name| ENV[name] = previous[name] }
        end
      end
    end
  end
end
