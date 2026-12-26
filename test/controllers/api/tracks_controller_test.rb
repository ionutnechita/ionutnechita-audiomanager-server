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

    test "index returns every track in id order when no page is asked for" do
      ids = Array.new(3) { |i| create_track(path: File.join(@music_dir, "#{i}.mp3"), slug: "t#{i}-mp3").id }

      get "/api/tracks"

      assert_response :success
      assert_equal ids, response.parsed_body.pluck("id")
      assert_nil response.headers["X-Total-Count"]
    end

    test "index returns the page selected with limit and offset" do
      ids = Array.new(5) { |i| create_track(path: File.join(@music_dir, "#{i}.mp3"), slug: "t#{i}-mp3").id }

      get "/api/tracks", params: { limit: 2, offset: 1 }
      assert_response :success
      assert_equal ids[1, 2], response.parsed_body.pluck("id")
      assert_equal "5", response.headers["X-Total-Count"]
      assert_equal %w[id title artist album format dash_url], response.parsed_body.first.keys

      get "/api/tracks", params: { limit: 2 }
      assert_equal ids[0, 2], response.parsed_body.pluck("id")

      get "/api/tracks", params: { offset: 3 }
      assert_equal ids[3, 2], response.parsed_body.pluck("id")

      get "/api/tracks", params: { limit: 2, offset: 10 }
      assert_response :success
      assert_equal [], response.parsed_body
      assert_equal "5", response.headers["X-Total-Count"]
    end

    test "index rejects limit and offset values that are not sensible numbers" do
      create_track

      [ { limit: "0" }, { limit: "-1" }, { limit: "abc" }, { limit: "1.5" }, { limit: "" }, { limit: "1001" },
        { limit: "99999999999999999999" }, { limit: [ "1" ] }, { limit: { a: 1 } },
        { offset: "-1" }, { offset: "x" }, { offset: "99999999999999999999" },
        { limit: "1", offset: "1 OR 1=1" }, { limit: "x", offset: "y" } ].each do |params|
        get "/api/tracks", params: params

        assert_response :bad_request, "expected 400 for #{params.inspect}"
        assert_match(/must be a whole number/, response.parsed_body["error"])
      end

      get "/api/tracks", params: { limit: "1000", offset: "0" }
      assert_response :success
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
