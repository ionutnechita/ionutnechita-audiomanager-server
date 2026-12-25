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
end
