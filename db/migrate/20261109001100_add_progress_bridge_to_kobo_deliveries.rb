class AddProgressBridgeToKoboDeliveries < ActiveRecord::Migration[8.1]
  def change
    add_column :kobo_deliveries, :progress_bridge, :json
  end
end
