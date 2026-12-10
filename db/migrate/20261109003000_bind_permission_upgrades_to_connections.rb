class BindPermissionUpgradesToConnections < ActiveRecord::Migration[8.1]
  def change
    add_column :api_tokens, :connection_key, :string
    add_index :api_tokens, [ :user_id, :connection_key ]
  end
end
