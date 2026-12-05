# frozen_string_literal: true

require "minitest/autorun"
require "open3"
require "tmpdir"
require "active_record"
require_relative "support/synthetic_volume"
require_relative "../lib/comparison"
require_relative "../lib/contracts"
require_relative "../lib/pins"
require_relative "../lib/scratch"

module Migration
  module Volume
    class QueueUpgradeTest < Minitest::Test
      REPO = File.expand_path("../../../..", __dir__)

      def setup
        @scratch = Dir.mktmpdir("m2-queue-upgrade-", Scratch.root)
      end

      def teardown
        ActiveRecord::Base.remove_connection
        FileUtils.rm_rf(@scratch)
      end

      def released_queue(release)
        volume = SyntheticVolume.new(Dir.mktmpdir(release.role, @scratch)).build
        path = File.join(volume.storage, Layout::QUEUE)
        File.delete(path)
        schema, status = Open3.capture2("git", "-C", REPO, "cat-file", "blob", "#{release.commit}:db/queue_schema.rb")
        assert status.success?, "the pinned #{release.role} queue schema is not in local history"
        schema_file = File.join(volume.root, "queue_schema.rb")
        File.write(schema_file, schema)
        connect(path) { load schema_file }
        volume.queue { |database| database.execute("INSERT INTO solid_queue_jobs (id, class_name, queue_name, arguments, created_at, updated_at) VALUES (7, 'KnownJob', 'default', 'ARGS', '2026-01-01', '2026-01-01')") }
        volume
      end

      def connect(path)
        ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: path)
        ActiveRecord::Migration.verbose = false
        yield
      ensure
        ActiveRecord::Base.remove_connection
      end

      def migrate_queue(volume)
        connect(File.join(volume.storage, Layout::QUEUE)) do
          ActiveRecord::MigrationContext.new(File.join(REPO, "db", "queue_migrate")).migrate
        end
      end

      def upgrade_findings(release, allowances)
        volume = released_queue(release)
        before = volume.capture(@scratch)
        migrate_queue(volume)
        Comparison.call(before, volume.capture(@scratch), allowances: allowances).map(&:to_s)
      end

      def test_the_candidate_queue_migrations_upgrade_each_pinned_release_within_the_upgrade_contract
        [ Pins::STABLE, Pins::BETA ].each do |release|
          assert_empty upgrade_findings(release, Contracts.upgrade), "#{release.role} queue upgrade"
          assert_empty upgrade_findings(release, Contracts.upgrade.merge(new_tables_empty: true)), "#{release.role} queue upgrade with empty new tables"
        end
      end

      def test_the_batch_column_is_named_when_the_contract_does_not_expect_a_schema_change
        assert_equal [ "production_queue.sqlite3:schema_migrations[[\"20261113120000\"]]:row-added", "production_queue.sqlite3:solid_queue_jobs.batch_id:column-added", "production_queue.sqlite3:solid_queue_jobs:definition-changed",
                       "production_queue.sqlite3:solid_queue_batch_executions:table-added", "production_queue.sqlite3:solid_queue_batches:table-added" ].sort,
                     upgrade_findings(Pins::BETA, Contracts.same_schema).sort
      end
    end
  end
end
