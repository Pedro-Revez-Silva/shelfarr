# frozen_string_literal: true

require "test_helper"

class AudiobookProbeServiceTest < ActiveSupport::TestCase
  teardown do
    AudiobookProbeService.reset_probe!
  end

  test "accepts a bounded probe result with an audio stream and positive duration" do
    with_fake_ffprobe('{"streams":[{"codec_type":"audio","duration":"12.5"}],"format":{"duration":"12.5"}}') do
      assert AudiobookProbeService.valid?("/tmp/book.mp3")
    end
  end

  test "rejects probe results without a positive-duration audio stream" do
    with_fake_ffprobe('{"streams":[{"codec_type":"video"}],"format":{"duration":"0"}}') do
      assert_not AudiobookProbeService.valid?("/tmp/not-audiobook.mp3")
    end
  end

  test "fails closed when ffprobe is unavailable" do
    with_path(Dir.mktmpdir) do
      assert RemoteResult.failed?(AudiobookProbeService.valid?("/tmp/book.mp3"))
    end
  end

  test "works with real ffprobe on a valid audio file" do
    skip "ffprobe not available" unless system("ffprobe", "-version", out: File::NULL, err: File::NULL)
    skip "ffmpeg not available" unless system("ffmpeg", "-version", out: File::NULL, err: File::NULL)

    Dir.mktmpdir do |dir|
      audio_file = File.join(dir, "test.mp3")
      generated = system(
        "ffmpeg", "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
        "-c:a", "libmp3lame", "-b:a", "64k", audio_file, "-y",
        in: File::NULL, out: File::NULL, err: File::NULL
      )

      assert generated, "Test audio file should be created"
      assert AudiobookProbeService.valid?(audio_file),
             "AudiobookProbeService should validate a real audio file with the actual ffprobe binary"

      File.open(audio_file, "rb") do |original|
        File.rename(audio_file, "#{audio_file}.held")
        File.write(audio_file, "not the original audio")
        held = File.for_fd(original.fileno, "rb", autoclose: false)
        held.seek(5)

        assert_nil held.path
        assert AudiobookProbeService.valid?(held), "Probe the held audio, even when its pathname was replaced"
        assert_equal 5, held.pos
      end
    end
  end

  test "reads chapter boundaries and the embedded Audible ID from the held audio" do
    skip "ffmpeg and ffprobe are required" unless %w[ffmpeg ffprobe].all? { |tool| system(tool, "-version", out: File::NULL, err: File::NULL) }

    Dir.mktmpdir do |directory|
      metadata = File.join(directory, "chapters.txt")
      File.write(metadata, <<~METADATA)
        ;FFMETADATA1
        ASIN=B000123456
        [CHAPTER]
        TIMEBASE=1/1000
        START=0
        END=1000
        title=Preface
        [CHAPTER]
        TIMEBASE=1/1000
        START=1000
        END=2500
        title=Introduction
      METADATA
      path = File.join(directory, "book.m4a")
      assert system("ffmpeg", "-f", "lavfi", "-i", "sine=frequency=440:duration=2.5",
        "-i", metadata, "-map_metadata", "1", "-map_chapters", "1", "-c:a", "aac",
        "-movflags", "use_metadata_tags", path, out: File::NULL, err: File::NULL)
      File.open(path, "rb") do |file|
        data = AudiobookProbeService.timeline(file, timeout: 2.0)
        assert_in_delta 2.5, data.dig("format", "duration").to_f, 0.05
        assert_equal "B000123456", data.dig("format", "tags", "ASIN")
        assert_equal [ [ "Preface", 0, 1 ], [ "Introduction", 1, 2.5 ] ],
          data["chapters"].map { |chapter| [ chapter.dig("tags", "title"), chapter["start_time"].to_f, chapter["end_time"].to_f ] }
      end
    end
  end

  private

  def with_fake_ffprobe(payload)
    Dir.mktmpdir do |directory|
      executable = File.join(directory, "ffprobe")
      File.write(executable, "#!/bin/sh\nprintf '%s' '#{payload}'\n")
      File.chmod(0o700, executable)
      with_path(directory) { yield }
    end
  end

  def with_path(path)
    previous = ENV.fetch("PATH", nil)
    ENV["PATH"] = path
    yield
  ensure
    ENV["PATH"] = previous
  end
end
