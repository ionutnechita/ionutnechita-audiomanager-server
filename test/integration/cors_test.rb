require "test_helper"

class CorsTest < ActionDispatch::IntegrationTest
  test "API responses allow cross-origin requests" do
    get "/api/tracks", headers: { "Origin" => "https://player.example.com" }

    assert_response :success
    assert_equal "*", response.headers["Access-Control-Allow-Origin"]
  end

  test "preflight requests are answered for the methods the API uses" do
    process :options, "/api/prepare-dash", headers: {
      "Origin" => "https://player.example.com",
      "Access-Control-Request-Method" => "POST",
      "Access-Control-Request-Headers" => "Content-Type, Authorization"
    }

    assert_response :success
    assert_equal "*", response.headers["Access-Control-Allow-Origin"]
    assert_equal "GET, POST, OPTIONS, HEAD", response.headers["Access-Control-Allow-Methods"]
    assert_match(/content-type/i, response.headers["Access-Control-Allow-Headers"])
  end

  test "preflight requests for methods the API does not use are not approved" do
    process :options, "/api/tracks", headers: {
      "Origin" => "https://player.example.com",
      "Access-Control-Request-Method" => "DELETE"
    }

    assert_nil response.headers["Access-Control-Allow-Origin"]
  end
end
