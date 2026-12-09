class CreateAgentSecretHandoffs < ActiveRecord::Migration[8.1]
  def change
    create_table :agent_secret_handoffs do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }
      t.references :api_token, foreign_key: { on_delete: :nullify }
      t.string :public_id, null: false
      t.string :target_kind, null: false
      t.string :target_key, null: false
      t.integer :target_record_id
      t.string :label, null: false
      t.string :hint
      t.string :status, null: false, default: "pending"
      t.datetime :expires_at, null: false
      t.datetime :fulfilled_at
      t.timestamps
    end
    add_index :agent_secret_handoffs, :public_id, unique: true
    add_index :agent_secret_handoffs, [ :status, :expires_at ]
  end
end
