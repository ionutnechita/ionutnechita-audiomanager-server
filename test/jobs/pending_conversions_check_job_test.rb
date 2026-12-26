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

  test "leaves a stuck conversion to a request that is claiming it at that moment" do
    track = create_track
    track.set_dash_status(status: "processing", started_at: 2.hours.ago.iso8601)
    # A prepare-dash request holds the claim lock while it marks the track.
    Rails.cache.write("dash_claim:#{track.id}", true)

    assert_no_enqueued_jobs only: DashConversionJob do
      PendingConversionsCheckJob.perform_now
    end
  end

  test "does not leave a track marked as processing when the conversion cannot be queued" do
    track = create_track
    track.set_dash_status(status: "processing", started_at: 2.hours.ago.iso8601)
    DashConversionJob.define_singleton_method(:perform_later) { |*| raise IOError, "queue is down" }

    assert_raises(IOError) { PendingConversionsCheckJob.perform_now }

    assert_equal({ status: "not_started" }, track.dash_status)
  ensure
    DashConversionJob.singleton_class.remove_method(:perform_later)
  end
end
