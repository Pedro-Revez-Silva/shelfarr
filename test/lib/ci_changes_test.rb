# frozen_string_literal: true

require "stringio"
require "test_helper"
load Rails.root.join("bin/ci-changes")

class CiChangesTest < ActiveSupport::TestCase
  test "empty input fails open with all flags true" do
    assert_equal CiChanges.all_true, CiChanges.classify([])
    assert_equal CiChanges.all_true, CiChanges.classify([ "", "\r" ])
  end

  test "docs-only changes skip ruby, companion, filesystem, and container jobs" do
    result = CiChanges.classify([ "docs/releases.md", "README.md" ])

    assert_equal({
      "ruby" => false,
      "companion" => false,
      "filesystem" => false,
      "container" => false
    }, result)
  end

  test "test-only change runs ruby checks without container, filesystem, or companion jobs" do
    result = CiChanges.classify([ "test/controllers/books_controller_test.rb" ])

    assert_equal({
      "ruby" => true,
      "companion" => false,
      "filesystem" => false,
      "container" => false
    }, result)
  end

  test "app asset, Rakefile, and controller changes trigger ruby and container jobs" do
    %w[app/controllers/books_controller.rb app/assets/tailwind/application.css Rakefile config.ru].each do |path|
      result = CiChanges.classify([ path ])
      assert_equal true, result.fetch("ruby"), path
      assert_equal true, result.fetch("container"), path
      assert_equal false, result.fetch("companion"), path
      assert_equal false, result.fetch("filesystem"), path
    end
  end

  test "filesystem, settings, and dockerignore changes trigger filesystem contracts" do
    %w[app/services/file_copy_service.rb app/services/settings_service.rb app/models/setting.rb .dockerignore].each do |path|
      result = CiChanges.classify([ path ])
      assert_equal true, result.fetch("ruby"), path
      assert_equal true, result.fetch("filesystem"), path
      assert_equal true, result.fetch("container"), path
      assert_equal false, result.fetch("companion"), path
    end
  end

  test "companion C# changes run companion without unrelated ruby or container jobs" do
    result = CiChanges.classify([ "services/libation_companion/src/Shelfarr.Libation.Companion/Program.cs" ])

    assert_equal({
      "ruby" => false,
      "companion" => true,
      "filesystem" => false,
      "container" => false
    }, result)
  end

  test "companion Dockerfile and global.json still trigger ruby workflow tests" do
    %w[
      services/libation_companion/Dockerfile
      services/libation_companion/global.json
      services/libation_companion/THIRD_PARTY_NOTICES.md
    ].each do |path|
      result = CiChanges.classify([ path ])
      assert_equal true, result.fetch("ruby"), path
      assert_equal true, result.fetch("companion"), path
    end
  end

  test "ci.yml workflow changes fail open across all CI jobs" do
    assert_equal CiChanges.all_true, CiChanges.classify([ ".github/workflows/ci.yml" ])
  end

  test "main supports --all, stdin newlines, and --null raw UTF-8 paths" do
    all_out = StringIO.new
    assert_equal 0, CiChanges.main([ "--all" ], input: StringIO.new(""), output: all_out)
    assert_equal "ruby=true\ncompanion=true\nfilesystem=true\ncontainer=true\n", all_out.string

    stdin_out = StringIO.new
    assert_equal 0, CiChanges.main([], input: StringIO.new("README.md\n"), output: stdin_out)
    assert_equal "ruby=false\ncompanion=false\nfilesystem=false\ncontainer=false\n", stdin_out.string

    nul_out = StringIO.new
    assert_equal 0, CiChanges.main([ "--null" ], input: StringIO.new("services/libation_companion/café.cs\0docs/notes.md\0"), output: nul_out)
    assert_equal "ruby=false\ncompanion=true\nfilesystem=false\ncontainer=false\n", nul_out.string

    raw_out = StringIO.new
    assert_equal 0, CiChanges.main([ "--null" ], input: StringIO.new("services/libation_companion/\xFF.cs\0".b), output: raw_out)
    assert_equal "ruby=false\ncompanion=true\nfilesystem=false\ncontainer=false\n", raw_out.string
  end
end
