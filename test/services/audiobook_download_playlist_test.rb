# frozen_string_literal: true

require "test_helper"

class AudiobookDownloadPlaylistTest < ActiveSupport::TestCase
  test "orders audio files naturally and supports nested folders and UTF-8 names" do
    playlist = AudiobookDownloadPlaylist.build([
      "disc 10/chapter 2.mp3",
      "cover.jpg",
      "disc 2/chapter 10.m4b",
      "disc 2/chapter 2.m4b",
      "disc 2/Überblick.flac"
    ])

    assert_equal "#EXTM3U\n./disc 2/chapter 2.m4b\n./disc 2/chapter 10.m4b\n" \
      "./disc 2/Überblick.flac\n./disc 10/chapter 2.mp3\n", playlist
  end

  test "existing playlists are not replaced even when nested or uppercase" do
    assert_nil AudiobookDownloadPlaylist.build([ "Disc 1/Existing.M3U", "chapter1.mp3" ])
    assert_nil AudiobookDownloadPlaylist.build([ "Existing.M3U8", "chapter1.mp3" ])
  end

  test "does not create playlists for folders without audio" do
    assert_nil AudiobookDownloadPlaylist.build([ "cover.jpg", "book.epub" ])
  end

  test "rejects audio filenames that could inject playlist directives" do
    assert_nil AudiobookDownloadPlaylist.build([ "chapter\n#EXTINF:999,Injected.mp3" ])
    assert_nil AudiobookDownloadPlaylist.build([ "../outside.mp3" ])
  end
end
