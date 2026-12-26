require "test_helper"

module Api
  class DashControllerTest < ActionDispatch::IntegrationTest
    include DashDirectories
    include ActiveJob::TestHelper

    test "prepare-dash queues a conversion and marks the track as processing" do
      track = create_track

      assert_enqueued_with(job: DashConversionJob, args: [ track.id ], queue: "dash_conversion") do
        post "/api/prepare-dash", params: { track: { track_id: track.id } }, as: :json
      end

      assert_response :success
      assert_equal({ "status" => "processing", "message" => "Processing has started" }, response.parsed_body)

      get "/api/status/#{track.id}"
      assert_equal "processing", response.parsed_body["status"]
    end

    test "prepare-dash does not queue a second conversion while one is running" do
      track = create_track
      track.set_dash_status(status: "processing")

      assert_no_enqueued_jobs do
        post "/api/prepare-dash", params: { track: { track_id: track.id } }, as: :json
      end

      assert_response :success
      assert_equal "Track is already being processed", response.parsed_body["message"]
    end

    test "prepare-dash queues again when the running conversion is stale" do
      track = create_track
      track.set_dash_status(status: "processing", started_at: 2.hours.ago.iso8601)

      assert_enqueued_with(job: DashConversionJob, args: [ track.id ]) do
        post "/api/prepare-dash", params: { track: { track_id: track.id } }, as: :json
      end
    end

    test "prepare-dash does not convert a track that is already ready" do
      track = create_track
      write_dash_file("song-mp3/manifest.mpd", "<MPD/>")

      assert_no_enqueued_jobs do
        post "/api/prepare-dash", params: { track: { track_id: track.id } }, as: :json
      end

      assert_response :success
      assert_equal({ "status" => "ready", "url" => "/dash/song-mp3/manifest.mpd" }, response.parsed_body)
    end

    test "prepare-dash responds with 503 and resets the status when the job cannot be queued" do
      track = create_track
      DashConversionJob.define_singleton_method(:perform_later) { |*| raise IOError, "queue is down" }

      post "/api/prepare-dash", params: { track: { track_id: track.id } }, as: :json

      assert_response :service_unavailable
      assert_equal({ "error" => "Conversion queue is unavailable" }, response.parsed_body)
      assert_equal({ status: "not_started" }, track.dash_status)
    ensure
      DashConversionJob.singleton_class.remove_method(:perform_later)
    end

    test "prepare-dash responds with 400 without a track id" do
      [ {}, { track: {} }, { track: "x" }, { track_id: 1 } ].each do |params|
        post "/api/prepare-dash", params: params, as: :json

        assert_response :bad_request, "expected 400 for #{params.inspect}"
        assert_equal({ "error" => "Track ID is required" }, response.parsed_body)
      end
    end

    test "prepare-dash responds with 404 for an unknown track" do
      post "/api/prepare-dash", params: { track: { track_id: 0 } }, as: :json

      assert_response :not_found
      assert_equal({ "error" => "Track not found" }, response.parsed_body)
    end

    test "only a whole number is taken for a track id" do
      track = create_track
      track.set_dash_status(status: "error", error: "Error creating DASH manifest")

      [ "#{track.id}abc", "#{track.id}e3", "#{track.id}%0A", "0x#{track.id}" ].each do |id|
        get "/api/status/#{id}"
        assert_response :not_found, "status of #{id}"

        get "/api/stream/#{id}"
        assert_response :not_found, "stream of #{id}"
      end

      [ "#{track.id} OR 1=1", "#{track.id}abc", track.id + 0.9, true ].each do |id|
        assert_no_enqueued_jobs do
          post "/api/prepare-dash", params: { track: { track_id: id } }, as: :json
        end
        assert_response :not_found, "prepare-dash of #{id.inspect}"
      end

      assert_enqueued_jobs 1, only: DashConversionJob do
        post "/api/prepare-dash", params: { track: { track_id: track.id.to_s } }, as: :json
      end
      assert_response :success
    end

    test "status reports not_started, error and ready" do
      track = create_track

      get "/api/status/#{track.id}"
      assert_equal({ "status" => "not_started" }, response.parsed_body)

      track.set_dash_status(status: "error", error: "boom")
      get "/api/status/#{track.id}"
      assert_equal({ "status" => "error", "error" => "boom" }, response.parsed_body)

      write_dash_file("song-mp3/manifest.mpd", "<MPD/>")
      get "/api/status/#{track.id}"
      assert_equal({ "status" => "ready", "url" => "/dash/song-mp3/manifest.mpd" }, response.parsed_body)
    end

    test "status responds with 404 for an unknown track" do
      get "/api/status/0"

      assert_response :not_found
    end

    test "stream redirects to the manifest when the track is ready" do
      track = create_track
      write_dash_file("song-mp3/manifest.mpd", "<MPD/>")

      get "/api/stream/#{track.id}"

      assert_redirected_to "/dash/song-mp3/manifest.mpd"
    end

    test "stream responds with 400 when the track is not ready and 404 when unknown" do
      track = create_track

      get "/api/stream/#{track.id}"
      assert_response :bad_request

      get "/api/stream/0"
      assert_response :not_found
    end
  end
end
