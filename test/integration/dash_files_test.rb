require "test_helper"

class DashFilesTest < ActionDispatch::IntegrationTest
  include DashDirectories

  test "serves a manifest with the DASH content type" do
    write_dash_file("song-mp3/manifest.mpd", "<MPD/>")

    get "/dash/song-mp3/manifest.mpd"

    assert_response :success
    assert_equal "application/dash+xml", response.media_type
    assert_equal "<MPD/>", response.body
  end

  test "serves media segments and honours range requests" do
    write_dash_file("song-mp3/stream.m4s", "0123456789")

    get "/dash/song-mp3/stream.m4s", headers: { "Range" => "bytes=2-5" }

    assert_response :partial_content
    assert_equal "video/iso.segment", response.media_type
    assert_equal "2345", response.body
  end

  test "a relative DASH directory is looked up in the application, whatever the working directory" do
    Rails.configuration.dash_config.dash_dir = Pathname.new(@dash_dir).relative_path_from(Rails.root).to_s
    write_dash_file("song-mp3/manifest.mpd", "<MPD/>")
    track = create_track

    # Where the files are served from is where the conversion puts them.
    Dir.chdir(@tmp_root) do
      assert track.dash_ready?
      get "/dash/song-mp3/manifest.mpd"
    end

    assert_response :success
    assert_equal "<MPD/>", response.body
  end

  test "responds with 404 for a missing file" do
    get "/dash/nope/manifest.mpd"

    assert_response :not_found
  end

  test "responds with 404 for a directory" do
    write_dash_file("song-mp3/manifest.mpd", "<MPD/>")

    get "/dash/song-mp3"

    assert_response :not_found
  end

  # The integration test session normalises URLs, so these go straight to the
  # Rack app with the path exactly as an attacker would send it.
  test "does not serve files outside the DASH directory" do
    secret = File.join(@tmp_root, "secret.txt")
    File.write(secret, "top secret")
    app = Rack::MockRequest.new(Rails.application)

    [
      "/dash/../secret.txt",
      "/dash/song/../../secret.txt",
      "/dash/%2e%2e/secret.txt",
      "/dash/..%2fsecret.txt",
      "/dash/#{secret}",
      "/dash/../../../../../../../../etc/passwd"
    ].each do |path|
      response = app.get(path)

      assert_equal 404, response.status, "expected 404 for #{path}"
      assert_no_match(/top secret|root:/, response.body)
    end
  end
end
