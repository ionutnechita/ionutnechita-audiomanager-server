class PendingConversionsCheckJob < ApplicationJob
  queue_as :default

  # Re-queues conversions that have been "processing" for too long, which
  # happens when a worker dies mid-conversion or the job is lost.
  def perform
    stuck = 0

    Track.find_each do |track|
      next unless track.dash_processing_stale?

      Rails.logger.info "Found stuck conversion for track: #{track.id} - #{track.title}"
      stuck += 1

      track.set_dash_status(status: "processing")
      DashConversionJob.perform_later(track.id)
    end

    Rails.logger.info "Re-queued #{stuck} stuck conversions"
  end
end
