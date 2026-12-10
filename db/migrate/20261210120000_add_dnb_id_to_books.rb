class AddDnbIdToBooks < ActiveRecord::Migration[8.1]
  def change
    add_column :books, :dnb_id, :string
    add_index :books, :dnb_id
  end
end
