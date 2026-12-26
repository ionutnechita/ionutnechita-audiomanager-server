class PendingConversionsCheckJob < ApplicationJob
  queue_as :default

  # Re-queues conversions that have been "processing" for too long, which
  # happens when a worker dies mid-conversion or the job is lost.
  def perform
    stuck = 0

    Track.find_each do |track|
      next unless track.dash_processing_stale?

      # The same claim as a prepare-dash request, so that a request arriving
      # at this moment and this job do not both queue the conversion.
      next unless track.claim_dash_conversion

      Rails.logger.info "Found stuck conversion for track: #{track.id} - #{track.title}"
      stuck += 1

      begin
        DashConversionJob.perform_later(track.id)
      rescue
        # Not queued after all: do not leave the track marked as processing.
        track.clear_dash_status
        raise
      end
    end

    Rails.logger.info "Re-queued #{stuck} stuck conversions"
  end
end
