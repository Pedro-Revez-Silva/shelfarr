# frozen_string_literal: true

class LibraryRemoval
  def self.call(book, delete_files:, user:, &admission)
    new(book, delete_files: delete_files, user: user).call(&admission)
  end

  def initialize(book, delete_files:, user:)
    @book = book
    @delete_files = delete_files
    @user = user
  end

  def call(&admission)
    @book.remove_from_library_as_admin!(delete_files: @delete_files, user: @user, &admission)
    delete_from_library_platform if @delete_files
  end

  private

  def delete_from_library_platform
    return unless LibraryPlatformClient.configured?
    return unless @book.file_path.present?

    if LibraryPlatformClient.delete_item_by_path(@book.file_path)
      Rails.logger.info("[LibraryRemoval] Deleted book ##{@book.id} from #{LibraryPlatformClient.display_name}")
    else
      Rails.logger.warn("[LibraryRemoval] Book ##{@book.id} was not found in #{LibraryPlatformClient.display_name}")
    end
  rescue LibraryPlatformClient::Error => error
    Rails.logger.error("[LibraryRemoval] Failed to delete book ##{@book.id} from #{LibraryPlatformClient.display_name}: #{error.class}")
  end
end
