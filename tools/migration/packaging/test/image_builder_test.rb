# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "../lib/image_builder"

module Migration
  module Packaging
    class ImageBuilderTest < Minitest::Test
      Status = Data.define(:success) do
        def success?
          success
        end
      end

      def build(context:, arguments:, success: true)
        calls = []
        Dir.mktmpdir("image-builder") do |scratch|
          builder = ImageBuilder.new(root: scratch, scratch: scratch, log: ->(_message) { })
          capture = lambda do |*argv|
            calls << argv
            [ "", Status.new(success) ]
          end
          Open3.stub(:capture2e, capture) { builder.send(:docker_build, "shelfarr-m2/candidate:0123456789ab", context, "Dockerfile", arguments) }
        end
        calls
      end

      def test_every_value_reaches_docker_as_one_argument_without_a_shell
        calls = build(context: "/scratch/contexts/candidate two; words", arguments: { "APP_VERSION" => "v1 && words | more", "RUBY_VERSION" => "3.3.13" })

        assert_equal [ [ { "DOCKER_BUILDKIT" => "1" }, "docker", "build", "--pull=false", "--tag", "shelfarr-m2/candidate:0123456789ab",
          "--file", "/scratch/contexts/candidate two; words/Dockerfile", "--label", "org.shelfarr.m2.source=candidate two; words",
          "--build-arg", "APP_VERSION=v1 && words | more", "--build-arg", "RUBY_VERSION=3.3.13", "/scratch/contexts/candidate two; words" ] ], calls
      end

      def test_a_failed_build_stops_with_the_image_named
        error = assert_raises(BuildFailed) { build(context: "/scratch/contexts/candidate", arguments: {}, success: false) }
        assert_equal "build of shelfarr-m2/candidate:0123456789ab failed; see the scratch log", error.message
      end
    end
  end
end
