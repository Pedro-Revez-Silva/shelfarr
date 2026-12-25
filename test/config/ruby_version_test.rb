# frozen_string_literal: true

require "test_helper"

class RubyVersionTest < ActiveSupport::TestCase
  test "runs Ruby 3.3.14 or newer" do
    assert_operator Gem::Version.new(RUBY_VERSION), :>=, Gem::Version.new("3.3.14")
  end

  test "migration packaging and volume pins match .ruby-version" do
    expected = Rails.root.join(".ruby-version").read.strip

    assert_includes Rails.root.join("tools/migration/packaging/lib/image_builder.rb").read, %("RUBY_VERSION" => "#{expected}")
    assert_includes Rails.root.join("tools/migration/packaging/lib/package_check.rb").read, "RUBY_VERSION=#{expected}"
    assert_includes Rails.root.join("tools/migration/volume/lib/pins.rb").read, "docker.io/library/ruby:#{expected}-slim"
  end
end
