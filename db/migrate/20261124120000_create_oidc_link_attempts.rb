class CreateOidcLinkAttempts < ActiveRecord::Migration[8.1]
  def change
    create_table :oidc_link_attempts do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }
      t.integer :session_id, null: false
      t.string :origin, null: false
      t.string :token_digest, null: false
      t.string :state_digest
      t.string :nonce
      t.string :receipt_digest
      t.integer :outcome_session_id
      t.string :provider_fingerprint, null: false
      t.string :status, null: false, default: "waiting"
      t.string :reason
      t.datetime :expires_at, null: false
      t.timestamps
    end
    add_index :oidc_link_attempts, :token_digest, unique: true
    add_index :oidc_link_attempts, :state_digest, unique: true
    add_index :oidc_link_attempts, :receipt_digest, unique: true
    add_index :oidc_link_attempts, :expires_at
    add_index :oidc_link_attempts, :outcome_session_id
  end
end
