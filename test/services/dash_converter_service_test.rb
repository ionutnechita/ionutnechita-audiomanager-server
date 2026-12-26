require "test_helper"

class DashConverterServiceTest < ActiveSupport::TestCase
  include DashDirectories

  FFMPEG_MANIFEST = <<~XML.freeze
    <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static">
      <AdaptationSet id="0">
        <Representation id="0" bandwidth="80000">
          <SegmentTemplate timescale="48000" initialization="x.mp4" media="y-$Number$.m4s">
          </SegmentTemplate>
        </Representation>
      </AdaptationSet>
    </MPD>
  XML

  # A stand-in for ffmpeg that records its arguments (one per line) and writes
  # a manifest to its last argument, like "ffmpeg ... manifest.mpd" does.
  def stub_ffmpeg_success
    @ffmpeg_args = File.join(@tmp_root, "ffmpeg-args")
    Rails.configuration.dash_config.ffmpeg_path = write_script("ffmpeg", <<~SH)
      printf '%s\\n' "$@" > '#{@ffmpeg_args}'
      for last; do :; done
      cat > "$last" <<'XML'
      #{FFMPEG_MANIFEST}
      XML
    SH
  end

  test "writes the manifest into the track's directory and marks the track ready" do
    stub_ffmpeg_success
    track = create_track(path: write_music_file("it's $(touch pwned).mp3"))

    assert DashConverterService.new(track).convert_to_dash

    manifest = File.join(@dash_dir, "song-mp3", "manifest.mpd")
    args = File.readlines(@ffmpeg_args, chomp: true)
    assert File.exist?(manifest)
    assert_equal "manifest.mpd", File.basename(args.last)
    assert_equal "file:#{track.path}", args[args.index("-i") + 1]
    assert_empty Dir.glob("**/pwned", base: @tmp_root)
    assert_equal({ status: "ready", url: "/dash/song-mp3/manifest.mpd" }, track.dash_status)
    assert_equal "/dash/song-mp3/manifest.mpd", Rails.cache.read("dash_status:#{track.id}")[:url]
  end

  test "passes a path that is not valid UTF-8 to ffmpeg byte for byte" do
    stub_ffmpeg_success
    path = File.join(@music_dir, "caf\xE9.mp3".b).force_encoding(Encoding::UTF_8)
    track = create_track(path: path, slug: "caf--mp3")

    assert DashConverterService.new(track.reload).convert_to_dash

    args = File.binread(@ffmpeg_args).lines(chomp: true)
    assert_equal "file:#{path}".b, args[args.index("-i") + 1]
    assert File.exist?(File.join(@dash_dir, "caf--mp3", "manifest.mpd"))
  end

  test "reads a track with a relative path from the application directory" do
    stub_ffmpeg_success
    absolute = write_music_file("song.mp3")
    track = create_track(path: Pathname.new(absolute).relative_path_from(Rails.root).to_s)

    Dir.chdir(@tmp_root) { assert DashConverterService.new(track).convert_to_dash }

    args = File.readlines(@ffmpeg_args, chomp: true)
    assert_equal absolute, File.expand_path(args[args.index("-i") + 1].delete_prefix("file:"))
    assert args[args.index("-i") + 1].start_with?("file:/")
  end

  test "rewrites the manifest for player compatibility" do
    stub_ffmpeg_success
    track = create_track

    DashConverterService.new(track).convert_to_dash

    manifest = File.read(File.join(@dash_dir, "song-mp3", "manifest.mpd"))
    assert_includes manifest, 'minBufferTime="PT4S"'
    assert_includes manifest, '<AdaptationSet mimeType="audio/mp4" contentType="audio"'
    assert_includes manifest, '<Representation codecs="opus"'
    assert_includes manifest, '<SegmentTemplate initialization="init.mp4" media="chunk-$Number$.m4s"'
  end

  test "does not make the track ready before ffmpeg has finished" do
    marker = File.join(@tmp_root, "ready-during-conversion")
    Rails.configuration.dash_config.ffmpeg_path = write_script("ffmpeg", <<~SH)
      for last; do :; done
      echo '<MPD xmlns="urn:mpeg:dash:schema:mpd:2011"></MPD>' > "$last"
      # ffmpeg writes its first manifest while it is still converting
      if [ -e '#{File.join(@dash_dir, "song-mp3", "manifest.mpd")}' ]; then touch '#{marker}'; fi
    SH
    track = create_track

    assert DashConverterService.new(track).convert_to_dash

    assert_not File.exist?(marker), "the manifest was visible while ffmpeg was running"
    assert track.dash_ready?
    assert_equal [ "song-mp3" ], Dir.children(@dash_dir)
  end

  test "leaves nothing behind when ffmpeg fails after writing a manifest" do
    Rails.configuration.dash_config.ffmpeg_path = write_script("ffmpeg", <<~SH)
      for last; do :; done
      echo '<MPD xmlns="urn:mpeg:dash:schema:mpd:2011"></MPD>' > "$last"
      exit 1
    SH
    track = create_track

    assert_not DashConverterService.new(track).convert_to_dash

    assert_not track.dash_ready?
    assert_equal "error", track.dash_status[:status]
    assert_empty Dir.children(@dash_dir)
  end

  test "replaces the output of an earlier conversion" do
    stub_ffmpeg_success
    track = create_track
    write_dash_file("song-mp3/old-segment.m4s", "old")

    assert DashConverterService.new(track).convert_to_dash

    assert_equal [ "manifest.mpd" ], Dir.children(File.join(@dash_dir, "song-mp3"))
  end

  test "discards the result for a track that was removed while ffmpeg was running" do
    stub_ffmpeg_success
    track = create_track
    Track.where(id: track.id).delete_all

    assert DashConverterService.new(track).convert_to_dash

    assert_empty Dir.children(@dash_dir)
    assert_nil Rails.cache.read("dash_status:#{track.id}")
  end

  test "leaves nothing behind for a track that is removed at the moment its result is published" do
    stub_ffmpeg_success
    track = create_track
    # The track goes away after the converter has checked that it exists.
    converter = Class.new(DashConverterService) do
      def publish(work_dir)
        Track.where(id: track.id).delete_all
        super
      end
    end

    assert converter.new(track).convert_to_dash

    assert_empty Dir.children(@dash_dir)
    assert_nil Rails.cache.read("dash_status:#{track.id}")
  end

  test "reports a failed conversion without leaking ffmpeg output" do
    Rails.configuration.dash_config.ffmpeg_path = write_script("ffmpeg", <<~SH)
      echo "/srv/private/music/song.mp3: No such file or directory" >&2
      exit 3
    SH
    track = create_track

    assert_not DashConverterService.new(track).convert_to_dash

    status = track.dash_status
    assert_equal "error", status[:status]
    assert_equal "Error creating DASH manifest (ffmpeg exited with status 3)", status[:error]
  end

  test "reports an error when ffmpeg is not installed" do
    Rails.configuration.dash_config.ffmpeg_path = File.join(@tmp_root, "no-such-ffmpeg")
    track = create_track

    assert_not DashConverterService.new(track).convert_to_dash

    status = track.dash_status
    assert_equal "error", status[:status]
    assert_no_match(/no-such-ffmpeg/, status[:error])
  end

  test "kills an ffmpeg that runs past the time limit and leaves the track in an error state" do
    Rails.configuration.dash_config.ffmpeg_path = write_script("ffmpeg", <<~SH)
      for last; do :; done
      echo '<MPD xmlns="urn:mpeg:dash:schema:mpd:2011"></MPD>' > "$last"
      sleep 30
    SH
    Rails.configuration.dash_config.ffmpeg_timeout = 0.2
    track = create_track
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_not DashConverterService.new(track).convert_to_dash

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    assert_not track.dash_ready?
    assert_equal({ status: "error", error: "Error creating DASH manifest (ffmpeg timed out)" }, track.dash_status)
    assert_empty Dir.children(@dash_dir)
  end

  test "removes scratch directories that a killed conversion left behind" do
    stub_ffmpeg_success
    track = create_track
    age = ->(relative_path, time) { File.utime(time.to_time, time.to_time, File.join(@dash_dir, relative_path)) }
    write_dash_file("song-mp3.tmp-0123abcd/stream.m4s", "partial")
    write_dash_file("other-flac.tmp-89ef4567/manifest.mpd", "partial")
    write_dash_file("slow-wav.tmp-11112222/stream.m4s", "still being written")
    write_dash_file("live-ogg.tmp-33334444/stream.m4s", "still being written")
    write_dash_file("old-mp3/manifest.mpd", "<MPD/>")
    age.call("song-mp3.tmp-0123abcd", 1.day.ago)
    age.call("other-flac.tmp-89ef4567", 3.hours.ago)
    # Within the ffmpeg time limit (one hour) plus the safety margin: the
    # conversion may still be running.
    age.call("slow-wav.tmp-11112222", 90.minutes.ago)
    age.call("old-mp3", 1.year.ago)

    assert DashConverterService.new(track).convert_to_dash

    assert_equal [ "live-ogg.tmp-33334444", "old-mp3", "slow-wav.tmp-11112222", "song-mp3" ],
                 Dir.children(@dash_dir).sort
  end

  test "the age at which a scratch directory is removed follows the ffmpeg time limit" do
    stub_ffmpeg_success
    Rails.configuration.dash_config.ffmpeg_timeout = 6.hours.to_i
    write_dash_file("other-flac.tmp-89ef4567/manifest.mpd", "partial")
    File.utime(5.hours.ago.to_time, 5.hours.ago.to_time, File.join(@dash_dir, "other-flac.tmp-89ef4567"))

    assert DashConverterService.new(create_track).convert_to_dash

    assert_includes Dir.children(@dash_dir), "other-flac.tmp-89ef4567"
  end
end
