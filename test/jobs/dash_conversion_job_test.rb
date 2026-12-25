require "test_helper"

class DashConversionJobTest < ActiveJob::TestCase
  include DashDirectories

  test "converts the track" do
    track = create_track
    Rails.configuration.dash_config.ffmpeg_path = write_script("ffmpeg", <<~SH)
      for last; do :; done
      echo '<MPD xmlns="urn:mpeg:dash:schema:mpd:2011"></MPD>' > "$last"
    SH

    DashConversionJob.perform_now(track.id)

    assert track.dash_ready?
  end

  test "does nothing for a track that is already converted" do
    track = create_track
    write_dash_file("song-mp3/manifest.mpd", "<MPD/>")
    ran = File.join(@tmp_root, "ffmpeg-ran")
    Rails.configuration.dash_config.ffmpeg_path = write_script("ffmpeg", "touch '#{ran}'")

    DashConversionJob.perform_now(track.id)

    assert_not File.exist?(ran), "ffmpeg ran for a track that was already converted"
    assert_equal "<MPD/>", File.read(File.join(@dash_dir, "song-mp3", "manifest.mpd"))
  end

  test "does nothing for a track that no longer exists" do
    assert_nothing_raised { DashConversionJob.perform_now(0) }
  end

  test "retries a failed conversion" do
    track = create_track
    Rails.configuration.dash_config.ffmpeg_path = write_script("ffmpeg", "exit 1")

    assert_enqueued_with(job: DashConversionJob, args: [ track.id ]) do
      DashConversionJob.perform_now(track.id)
    end
    assert_equal "error", track.dash_status[:status]
  end

  test "gives up after three attempts without raising" do
    track = create_track
    attempts = File.join(@tmp_root, "attempts")
    Rails.configuration.dash_config.ffmpeg_path = write_script("ffmpeg", "echo x >> '#{attempts}'; exit 1")

    assert_nothing_raised do
      perform_enqueued_jobs { DashConversionJob.perform_later(track.id) }
    end

    assert_equal 3, File.readlines(attempts).size
    assert_no_enqueued_jobs
    assert_equal "error", track.dash_status[:status]
  end
end
