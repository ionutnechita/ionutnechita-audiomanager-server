require "test_helper"

class ErrorsControllerTest < ActionDispatch::IntegrationTest
  test "not_found responds with 404 and a JSON error" do
    get errors_not_found_url

    assert_response :not_found
    assert_equal({ "error" => "Resource not found", "status" => 404 }, response.parsed_body)
  end

  test "internal_error responds with 500 and a JSON error" do
    get errors_internal_error_url

    assert_response :internal_server_error
    assert_equal({ "error" => "Internal server error", "status" => 500 }, response.parsed_body)
  end

  # Renders errors as in production, where they go through the routes
  # (config.exceptions_app) instead of the debug page.
  def as_in_production
    env_config = Rails.application.env_config
    original = env_config.slice("action_dispatch.show_exceptions", "action_dispatch.show_detailed_exceptions")
    env_config.merge!("action_dispatch.show_exceptions" => :all, "action_dispatch.show_detailed_exceptions" => false)
    yield
  ensure
    env_config.merge!(original)
  end

  test "a request body that cannot be parsed is answered with 400 and a JSON error" do
    as_in_production do
      post "/api/prepare-dash", params: "{not json", headers: { "Content-Type" => "application/json" }
    end

    assert_response :bad_request
    assert_equal "application/json", response.media_type
    assert_equal({ "error" => "Bad Request", "status" => 400 }, response.parsed_body)
  end

  test "a parameter that is not valid UTF-8 is answered with 400 and a JSON error" do
    as_in_production { get "/api/tracks?limit=%ff" }

    assert_response :bad_request
    assert_equal({ "error" => "Bad Request", "status" => 400 }, response.parsed_body)
  end

  test "an Accept header that cannot be read is answered with 406 and a JSON error" do
    as_in_production { get "/api/tracks", headers: { "Accept" => "garbage/;;" } }

    assert_response :not_acceptable
    assert_equal({ "error" => "Not Acceptable", "status" => 406 }, response.parsed_body)
  end

  test "an unknown route is answered with 404 and a JSON error, whatever its body" do
    as_in_production do
      post "/nothing", params: "{not json", headers: { "Content-Type" => "application/json" }
    end

    assert_response :not_found
    assert_equal({ "error" => "Resource not found", "status" => 404 }, response.parsed_body)
  end

  test "an unknown route is answered with 404 and a JSON error, whatever its parameters" do
    as_in_production { get "/nothing?limit=%ff" }

    assert_response :not_found
    assert_equal({ "error" => "Resource not found", "status" => 404 }, response.parsed_body)
  end

  test "a path that is a number but not an error status is an unknown route" do
    [ "/200", "/302", "/499", "/4040" ].each do |path|
      as_in_production { get path }

      assert_response :not_found, path
      assert_equal({ "error" => "Resource not found", "status" => 404 }, response.parsed_body)
    end
  end
end
