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
  end
end
