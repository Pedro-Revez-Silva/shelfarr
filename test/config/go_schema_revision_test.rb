# frozen_string_literal: true

require "test_helper"

class GoSchemaRevisionTest < ActiveSupport::TestCase
  GUARDS = {
    "Go runtime startup" => "apps/server/internal/live/live.go",
    "Go request admission and acquisition" => "apps/server/internal/admission/admission.go"
  }.freeze

  def schema_revision
    Rails.root.join("db/schema.rb").read[/ActiveRecord::Schema\[[\d.]+\]\.define\(version: ([\d_]+)\)/, 1].delete("_")
  end

  def supported_revisions(path)
    Rails.root.join(path).read[/SupportedRevisions\s*=\s*\[\]string\{([^}]*)\}/, 1].to_s.scan(/"(\d+)"/).flatten
  end

  test "each Go schema guard accepts the database the checkout's migrations produce" do
    revision = schema_revision
    assert_equal ActiveRecord::Base.connection_pool.migration_context.current_version.to_s, revision
    GUARDS.each do |guard, path|
      assert_includes supported_revisions(path), revision, "#{guard} (#{path}) would refuse a database at #{revision}"
    end
  end
end
