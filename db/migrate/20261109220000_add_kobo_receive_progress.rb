#
class AddKoboReceiveProgress < ActiveRecord::Migration[8.1]
  def change
    add_column :kobo_devices, :receive_progress, :boolean, default: false, null: false
    add_column :kobo_deliveries, :file_sync_revision, :integer
    add_column :kobo_deliveries, :progress_outbound, :json

    reversible do |direction|
      direction.up { execute "UPDATE kobo_deliveries SET file_sync_revision = sync_revision" }
    end
  end
end
