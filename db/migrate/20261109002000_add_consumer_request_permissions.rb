class AddConsumerRequestPermissions < ActiveRecord::Migration[8.1]
  def change
    add_column :consumer_device_grants, :scopes, :text
    add_column :consumer_device_grants, :replaces_api_token_id, :integer
    add_column :api_tokens, :issued_via, :string
    add_column :api_tokens, :replaces_api_token_id, :integer
  end
end
