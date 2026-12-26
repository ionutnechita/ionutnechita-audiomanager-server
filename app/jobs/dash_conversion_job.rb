class DashConversionJob < ApplicationJob
  queue_as :dash_conversion

  # How many times a failing conversion is tried
  ATTEMPTS = 3

  # Try a failing conversion three times, then give up. The block keeps the
  # error from reaching the queue backend, which would otherwise start its own
  # retry cycle (Sidekiq retries for weeks) for a file that cannot be converted.
  retry_on StandardError, attempts: ATTEMPTS, wait: 5.seconds do |job, error|
    Rails.logger.error("DashConversionJob: Giving up on track_id=#{job.arguments.first}: #{error.message}")
  end

  def perform(track_id)
    Rails.logger.info("DashConversionJob: Starting processing for track_id=#{track_id}")

    # Find the track
    track = Track.find_by(id: track_id)

    unless track
      Rails.logger.error("DashConversionJob: Track with id=#{track_id} not found")
      return
    end

    # A track can be queued twice (see Track#with_dash_conversion_lock); the
    # job that finds another one at work leaves the track to it.
    unless track.with_dash_conversion_lock { convert(track) }
      Rails.logger.info("DashConversionJob: Track '#{track.title}' is being converted by another job")
    end
  end

  private

  def convert(track)
    # A conversion that was queued twice must not redo (and briefly replace)
    # the output of the first one.
    if track.dash_ready?
      Rails.logger.info("DashConversionJob: Track '#{track.title}' is already converted")
      return
    end

    Rails.logger.info("DashConversionJob: Processing track '#{track.title}'")

    # Initialize the conversion service and execute the conversion
    service = DashConverterService.new(track)

    if service.convert_to_dash
      Rails.logger.info("DashConversionJob: Conversion completed successfully for '#{track.title}'")
    else
      Rails.logger.error("DashConversionJob: Conversion failed for '#{track.title}'")

      # Another attempt follows in a few seconds. Until then the track is
      # still being worked on: reporting the error now would let a
      # prepare-dash request queue a second job next to the retry.
      track.set_dash_status(status: "processing") if executions < ATTEMPTS

      raise "DASH conversion failed for track_id=#{track.id}"
    end
  end
end
