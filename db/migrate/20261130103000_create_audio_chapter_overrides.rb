class CreateAudioChapterOverrides < ActiveRecord::Migration[8.1]
  def change
    create_table :audio_chapter_overrides do |table|
      table.references :book, null: false, foreign_key: { on_delete: :cascade }, index: false
      table.string :asset_id, null: false
      table.json :chapters, null: false
      table.timestamps

      table.index %i[book_id asset_id], unique: true
    end
  end
end
