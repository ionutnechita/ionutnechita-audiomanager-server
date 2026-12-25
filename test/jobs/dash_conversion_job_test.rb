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
end
