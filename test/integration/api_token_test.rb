require "test_helper"

class ApiTokenTest < ActionDispatch::IntegrationTest
  include DashDirectories
  include ActiveJob::TestHelper

  setup do
    @original_token = ENV["API_TOKEN"]
    ENV["API_TOKEN"] = "s3cret-token"
  end

  teardown do
    ENV["API_TOKEN"] = @original_token
    Api::TracksController::SCAN_RUNNING.make_false
  end

  test "rescan and prepare-dash are rejected without the token" do
    track = create_track
    Api::TracksController::SCAN_RUNNING.make_true # a rejected request must not get this far

    assert_no_enqueued_jobs do
      [ {}, { "Authorization" => "Bearer wrong" }, { "Authorization" => "s3cret-token" },
        { "Authorization" => "Basic s3cret-token" } ].each do |headers|
        post "/api/tracks/rescan", headers: headers
        assert_response :unauthorized
        assert_equal({ "error" => "Unauthorized" }, response.parsed_body)

        post "/api/prepare-dash", params: { track: { track_id: track.id } }, headers: headers, as: :json
        assert_response :unauthorized
      end
    end
  end

  test "rescan and prepare-dash are accepted with the token" do
    track = create_track
    Api::TracksController::SCAN_RUNNING.make_true
    headers = { "Authorization" => "Bearer s3cret-token" }

    post "/api/tracks/rescan", headers: headers
    assert_response :success

    assert_enqueued_with(job: DashConversionJob, args: [ track.id ]) do
      post "/api/prepare-dash", params: { track: { track_id: track.id } }, headers: headers, as: :json
    end
    assert_response :success
  end

  test "the Bearer scheme is matched case-insensitively, the token is not" do
    Api::TracksController::SCAN_RUNNING.make_true

    [ "bearer s3cret-token", "BEARER s3cret-token" ].each do |authorization|
      post "/api/tracks/rescan", headers: { "Authorization" => authorization }
      assert_response :success, "expected #{authorization.inspect} to be accepted"
    end

    post "/api/tracks/rescan", headers: { "Authorization" => "bearer S3CRET-TOKEN" }
    assert_response :unauthorized
  end

  test "read-only endpoints stay public" do
    track = create_track
    write_dash_file("song-mp3/manifest.mpd", "<MPD/>")

    get "/api/tracks"
    assert_response :success

    get "/api/status/#{track.id}"
    assert_response :success

    get "/api/stream/#{track.id}"
    assert_response :redirect

    get "/dash/song-mp3/manifest.mpd"
    assert_response :success
  end

  test "an empty API_TOKEN leaves the API open" do
    ENV["API_TOKEN"] = ""
    Api::TracksController::SCAN_RUNNING.make_true

    post "/api/tracks/rescan"

    assert_response :success
  end
end
