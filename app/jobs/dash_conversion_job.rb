class DashConversionJob < ApplicationJob
  queue_as :dash_conversion

  # Try a failing conversion three times, then give up. The block keeps the
  # error from reaching the queue backend, which would otherwise start its own
  # retry cycle (Sidekiq retries for weeks) for a file that cannot be converted.
  retry_on StandardError, attempts: 3, wait: 5.seconds do |job, error|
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
      raise "DASH conversion failed for track_id=#{track_id}"
    end
  end
end
