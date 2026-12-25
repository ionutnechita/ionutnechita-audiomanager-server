require "test_helper"

module Api
  class TracksControllerTest < ActionDispatch::IntegrationTest
    include DashDirectories

    test "index lists tracks with their DASH URL when ready" do
      ready = create_track
      pending = create_track(title: "Other", path: File.join(@music_dir, "other.flac"), slug: "other-flac", format: "flac")
      write_dash_file("song-mp3/manifest.mpd", "<MPD/>")

      get "/api/tracks"

      assert_response :success
      assert_equal [
        { "id" => ready.id, "title" => "Song", "artist" => "Artist", "album" => "Album",
          "format" => "mp3", "dash_url" => "/dash/song-mp3/manifest.mpd" },
        { "id" => pending.id, "title" => "Other", "artist" => "Artist", "album" => "Album",
          "format" => "flac", "dash_url" => nil }
      ], response.parsed_body.sort_by { |track| track["id"] }
    end

    test "index does not expose file system paths" do
      create_track

      get "/api/tracks"

      assert_no_match(/#{Regexp.escape(@music_dir)}/, response.body)
    end

    test "rescan starts a background scan" do
      post "/api/tracks/rescan"

      assert_response :success
      assert_equal({ "status" => "success", "message" => "Rescanning has begun" }, response.parsed_body)

      # The music directory is empty, so the scan finishes almost immediately.
      100.times { TracksController::SCAN_RUNNING.true? ? sleep(0.05) : break }
      assert TracksController::SCAN_RUNNING.false?, "the scan should release its lock when done"
    end

    test "rescan does not start a second scan while one is running" do
      TracksController::SCAN_RUNNING.make_true

      assert_no_difference -> { Thread.list.size } do
        post "/api/tracks/rescan"
      end

      assert_response :success
      assert_equal "Rescanning is already in progress", response.parsed_body["message"]
    ensure
      TracksController::SCAN_RUNNING.make_false
    end
  end
end
