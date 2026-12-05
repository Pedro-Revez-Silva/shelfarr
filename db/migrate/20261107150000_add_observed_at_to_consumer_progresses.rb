class AddObservedAtToConsumerProgresses < ActiveRecord::Migration[8.1]
  def change
    add_column :consumer_progresses, :observed_at, :datetime
  end
end
