module Api
  class TracksController < ApplicationController
    SCAN_RUNNING = Concurrent::AtomicBoolean.new(false)

    before_action :require_api_token, only: :rescan

    # GET /api/tracks
    # Returns the list of tracks
    def index
      @tracks = Track.all
      render json: @tracks.map { |track| track_to_json(track) }
    end

    # POST /api/tracks/rescan
    # Rescans the music directory in the background. Only one scan runs at a
    # time in this process; requests made meanwhile do not start another.
    def rescan
      unless SCAN_RUNNING.make_true
        return render json: {
          status: "success",
          message: "Rescanning is already in progress"
        }
      end

      Thread.new do
        # The executor returns the thread's database connection to the pool.
        Rails.application.executor.wrap do
          count = Track.scan_music_directory
          Rails.logger.info "Found #{count} tracks after rescanning"
        end
      rescue => e
        Rails.logger.error "Rescanning failed: #{e.class}: #{e.message}"
      ensure
        SCAN_RUNNING.make_false
      end

      render json: {
        status: "success",
        message: "Rescanning has begun"
      }
    end

    private

    # Converts a track to JSON format
    def track_to_json(track)
      {
        id: track.id,
        title: track.title,
        artist: track.artist,
        album: track.album,
        format: track.format,
        dash_url: track.dash_url
      }
    end
  end
end
