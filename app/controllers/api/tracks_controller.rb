module Api
  class TracksController < ApplicationController
    SCAN_RUNNING = Concurrent::AtomicBoolean.new(false)

    before_action :require_api_token, only: :rescan

    # The most tracks a client can ask for in one page
    MAX_LIMIT = 1000

    # GET /api/tracks
    # Returns the list of tracks: all of them, or the page selected with the
    # optional limit and offset parameters.
    def index
      limit = page_param(:limit, 1..MAX_LIMIT)
      offset = page_param(:offset, 0..) unless performed?
      return if performed?

      @tracks = Track.order(:id)

      if limit || offset
        # Each track costs a file system check for its manifest, so a large
        # library is best read a page at a time.
        @tracks = @tracks.limit(limit).offset(offset)
        response.headers["X-Total-Count"] = Track.count.to_s
      end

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

    # Reads an optional whole-number parameter. Renders 400 and returns nil
    # when it is not a number or outside +range+.
    def page_param(name, range)
      value = params[name]
      return nil if value.nil?

      # The length limit keeps the number within what the database accepts.
      number = value.to_i if value.is_a?(String) && value.match?(/\A\d{1,9}\z/)
      return number if number && range.cover?(number)

      bounds = range.end ? "between #{range.begin} and #{range.end}" : "#{range.begin} or more"
      render json: { error: "#{name} must be a whole number, #{bounds}" }, status: :bad_request
      nil
    end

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
