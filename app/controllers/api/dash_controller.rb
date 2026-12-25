module Api
  class DashController < ApplicationController
    before_action :require_api_token, only: :prepare_dash

    # POST /api/prepare-dash
    # Prepares a track for DASH streaming
    def prepare_dash
      track_id = dash_params[:track_id]

      if track_id.blank?
        return render json: { error: "Track ID is required" }, status: :bad_request
      end

      track = Track.find_by(id: track_id)
      unless track
        return render json: { error: "Track not found" }, status: :not_found
      end

      # Nothing to do if the manifest already exists
      return render json: track.dash_status if track.dash_ready?

      # Mark the track as processing, unless it is already being processed.
      # Of several simultaneous requests only one gets past this point.
      unless track.claim_dash_conversion
        return render json: {
          status: "processing",
          message: "Track is already being processed"
        }
      end

      # Add conversion job to queue
      begin
        DashConversionJob.perform_later(track.id)
      rescue => e
        # The queue backend (Redis) is unreachable: do not leave the track
        # marked as processing when no job exists to finish it.
        Rails.logger.error("Could not queue DASH conversion for track #{track.id}: #{e.class}: #{e.message}")
        track.clear_dash_status
        return render json: { error: "Conversion queue is unavailable" }, status: :service_unavailable
      end

      render json: {
        status: "processing",
        message: "Processing has started"
      }
    end

    # GET /api/status/:id
    # Returns the DASH processing status for a track
    def status
      track = Track.find_by(id: params[:id])

      unless track
        return render json: { error: "Track not found" }, status: :not_found
      end

      render json: track.dash_status
    end

    def stream
      track = Track.find_by(id: params[:id])

      unless track
        return render json: { error: "Track not found" }, status: :not_found
      end

      unless track.dash_ready?
        return render json: { error: "Track is not ready for streaming" }, status: :bad_request
      end

      # Redirect directly to the DASH manifest
      redirect_to "/dash/#{track.slug}/manifest.mpd"
    end

    private

    # Accepts { "track": { "track_id": 1 } }; anything else yields no track_id.
    def dash_params
      params.fetch(:track, {}).then { |track| track.respond_to?(:permit) ? track.permit(:track_id) : {} }
    end
  end
end
