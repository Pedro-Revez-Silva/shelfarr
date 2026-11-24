# frozen_string_literal: true

class RequestLibraryMatches
  SETTING_KEYS = %i[
    audiobookshelf_audiobook_library_id
    audiobookshelf_ebook_library_id
    audiobookshelf_comicbook_library_id
    audiobookshelf_audiobook_scan_library_ids
    audiobookshelf_ebook_scan_library_ids
    audiobookshelf_comicbook_scan_library_ids
  ].freeze
  EVERY_LIBRARY = nil

  def best_by_book(books)
    return {} unless LibraryItem.available_for_matching.exists?

    matcher = AudiobookshelfLibraryMatcherService.new
    books.uniq.each_with_object({}) do |book, matches|
      matches[book.id] = matcher.matches_for(title: book.title, author: book.author, limit: 1, library_ids: library_ids_for(book.book_type))
    end
  end

  def library_ids_for(book_type)
    return EVERY_LIBRARY if settings.values.all?(&:empty?)

    library_ids = case book_type.to_s
    when "audiobook"
      settings[:audiobookshelf_audiobook_library_id] + settings[:audiobookshelf_audiobook_scan_library_ids]
    when "comicbook"
      delivery_ids = settings[:audiobookshelf_comicbook_library_id].presence ||
                     settings[:audiobookshelf_ebook_library_id]
      delivery_ids + settings[:audiobookshelf_comicbook_scan_library_ids]
    else
      settings[:audiobookshelf_ebook_library_id] + settings[:audiobookshelf_ebook_scan_library_ids]
    end

    library_ids.uniq.sort
  end

  def settings
    @settings ||= SETTING_KEYS.index_with do |key|
      SettingsService.get(key).to_s.split(",").map(&:strip).filter_map(&:presence).uniq
    end
  end

  def explicitly_assigned_by_book_type
    {
      "audiobook" => settings[:audiobookshelf_audiobook_library_id] + settings[:audiobookshelf_audiobook_scan_library_ids],
      "ebook" => settings[:audiobookshelf_ebook_library_id] + settings[:audiobookshelf_ebook_scan_library_ids],
      "comicbook" => settings[:audiobookshelf_comicbook_library_id] + settings[:audiobookshelf_comicbook_scan_library_ids]
    }.transform_values { |ids| ids.uniq.sort }
  end
end
