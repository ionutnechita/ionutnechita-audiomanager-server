require "test_helper"

class PendingConversionsCheckJobTest < ActiveJob::TestCase
  include DashDirectories

  test "re-queues only conversions that have been processing for too long" do
    stuck = create_track
    running = create_track(path: File.join(@music_dir, "b.mp3"), slug: "b-mp3")
    failed = create_track(path: File.join(@music_dir, "c.mp3"), slug: "c-mp3")
    create_track(path: File.join(@music_dir, "d.mp3"), slug: "d-mp3")
    stuck.set_dash_status(status: "processing", started_at: 71.minutes.ago.iso8601)
    running.set_dash_status(status: "processing")
    failed.set_dash_status(status: "error", error: "boom")

    assert_enqueued_jobs 1, only: DashConversionJob do
      PendingConversionsCheckJob.perform_now
    end

    assert_enqueued_with(job: DashConversionJob, args: [ stuck.id ])
    assert stuck.dash_processing?, "the re-queued conversion should count as running again"
  end

  test "treats a processing status without a start time as stuck" do
    track = create_track
    Rails.cache.write("dash_status:#{track.id}", { status: "processing" })

    assert_enqueued_with(job: DashConversionJob, args: [ track.id ]) do
      PendingConversionsCheckJob.perform_now
    end
  end
end
