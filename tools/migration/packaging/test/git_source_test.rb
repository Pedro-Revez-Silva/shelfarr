# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/git_source"
require_relative "../../volume/lib/scratch"

module Migration
  module Packaging
    class GitSourceTest < Minitest::Test
      def git(root, *arguments)
        GitSource.git(root, *arguments)
      end

      def test_an_export_has_the_modes_of_a_release_checkout_whatever_the_host_umask
        Dir.mktmpdir("git-source-", Volume::Scratch.root) do |scratch|
          repository = File.join(scratch, "repository")
          FileUtils.mkdir_p(File.join(repository, "bin"))
          File.write(File.join(repository, "Gemfile"), "source 'https://rubygems.org'\n")
          File.write(File.join(repository, "bin", "rails"), "#!/usr/bin/env ruby\n")
          File.chmod(0o755, File.join(repository, "bin", "rails"))
          git(repository, "init", "--quiet")
          git(repository, "add", ".")
          git(repository, "-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "fixture")
          destination = File.join(scratch, "export")
          previous = File.umask(0o077)
          begin
            GitSource.export(repository, git(repository, "rev-parse", "HEAD"), destination)
          ensure
            File.umask(previous)
          end
          modes = %w[Gemfile bin bin/rails].to_h { |name| [ name, File.stat(File.join(destination, name)).mode & 0o7777 ] }
          assert_equal({ "Gemfile" => 0o644, "bin" => 0o755, "bin/rails" => 0o755 }, modes)
        end
      end
    end
  end
end
