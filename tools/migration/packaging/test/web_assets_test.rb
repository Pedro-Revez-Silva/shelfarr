# frozen_string_literal: true

require "minitest/autorun"
require "json"
require_relative "../lib/package_check"

module Migration
  module Packaging
    class WebAssetsTest < Minitest::Test
      SHELL = { "shell-0123456789abcdef.js" => "a" * 64, "shell-fedcba9876543210.css" => "b" * 64 }.freeze
      PAGES = { "pdf-engine-0011223344556677.js" => "c" * 64, "cmap-Adobe-1122334455667788.bcmap" => "d" * 64 }.freeze

      def manifest(files)
        JSON.generate({ "version" => 1, "files" => files.transform_values { |sha256| { "sha256" => sha256, "size" => 1 } } })
      end

      def matches?(found, shell: SHELL, pages: PAGES)
        PackageCheck.web_assets_match_manifests?([ manifest(shell), manifest(pages) ], found)
      end

      def test_accepts_a_payload_described_by_both_manifests_together
        assert matches?(SHELL.merge(PAGES))
      end

      def test_rejects_a_payload_checked_against_only_the_shell_manifest
        refute matches?(SHELL)
        refute matches?(SHELL.merge(PAGES), pages: {})
      end

      def test_rejects_a_changed_missing_or_unlisted_file
        refute matches?(SHELL.merge(PAGES).merge("pdf-engine-0011223344556677.js" => "e" * 64))
        refute matches?(SHELL.merge(PAGES).except("cmap-Adobe-1122334455667788.bcmap"))
        refute matches?(SHELL.merge(PAGES).merge("stray.js" => "f" * 64))
      end

      def test_rejects_a_file_claimed_by_both_manifests
        overlapping = PAGES.merge(SHELL.first(1).to_h)
        refute matches?(SHELL.merge(PAGES), pages: overlapping)
      end

      def test_rejects_a_manifest_that_is_missing_or_malformed
        refute PackageCheck.web_assets_match_manifests?([ manifest(SHELL), "" ], SHELL)
        refute PackageCheck.web_assets_match_manifests?([ manifest(SHELL), JSON.generate({ "version" => 1 }) ], SHELL)
      end
    end
  end
end
