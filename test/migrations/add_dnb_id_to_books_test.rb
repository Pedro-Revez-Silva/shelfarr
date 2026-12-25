# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261210120000_add_dnb_id_to_books")

class AddDnbIdToBooksTest < ActiveSupport::TestCase
  class IsolatedMigrationRecord < ActiveRecord::Base
    self.abstract_class = true
  end

  setup do
    IsolatedMigrationRecord.establish_connection(adapter: "sqlite3", database: ":memory:")
    @connection = IsolatedMigrationRecord.connection
    @connection.create_table(:books) { |table| table.string :title, null: false }
    @connection.execute("INSERT INTO books (title) VALUES ('Ebook'), ('Audiobook')")
    @migration = AddDnbIdToBooks.new
    @migration.verbose = false
  end

  teardown do
    IsolatedMigrationRecord.remove_connection
  end

  test "keeps existing books, lets formats share a record id and rolls back" do
    @migration.exec_migration(@connection, :up)

    assert @connection.index_exists?(:books, :dnb_id, unique: false)
    assert_equal [ [ "Ebook", nil ], [ "Audiobook", nil ] ], @connection.select_rows("SELECT title, dnb_id FROM books ORDER BY id")
    @connection.execute("UPDATE books SET dnb_id = '958577617'")

    @migration.exec_migration(@connection, :down)

    assert_not @connection.column_exists?(:books, :dnb_id)
    assert_equal %w[Ebook Audiobook], @connection.select_values("SELECT title FROM books ORDER BY id")
  end
end
