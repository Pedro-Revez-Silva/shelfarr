# frozen_string_literal: true

# Creates a virtual playlist for an audiobook ZIP without modifying the source
# library. Entries must use the exact relative names that appear in the ZIP.
class AudiobookDownloadPlaylist
  FILENAME = "playlist.m3u"
  PLAYLIST_EXTENSIONS = %w[.m3u .m3u8].freeze

  def self.build(paths)
    paths = paths.to_a
    return if paths.any? { |path| PLAYLIST_EXTENSIONS.include?(File.extname(path).downcase) }

    chapters = paths.select do |path|
      LibraryDestinationOccupancy::AUDIO_EXTENSIONS.include?(File.extname(path).delete_prefix(".").downcase)
    end
    return if chapters.empty? || chapters.any? { |path| unsafe_entry?(path) }

    ordered = chapters.sort_by { |path| natural_key(path) }
    ("#EXTM3U\n" + ordered.map { |path| "./#{path}\n" }.join).encode(Encoding::UTF_8)
  end

  def self.unsafe_entry?(path)
    path.empty? || path.start_with?("/") || path.include?("\\") ||
      path.match?(/[\x00-\x1f\x7f]/) || path.split("/").any? { |part| [ "", ".", ".." ].include?(part) }
  end
  private_class_method :unsafe_entry?

  def self.natural_key(path)
    path.downcase.scan(/\d+|\D+/).map do |part|
      part.match?(/\A\d+\z/) ? [ 0, part.to_i, part.length ] : [ 1, part ]
    end
  end
  private_class_method :natural_key
end
