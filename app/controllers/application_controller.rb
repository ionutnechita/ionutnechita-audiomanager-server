class ApplicationController < ActionController::API
  # CORS headers are added by Rack::Cors (config/initializers/cors.rb).

  private

  # Protects actions that start work on the server (rescans, conversions).
  # Authentication is opt-in: when API_TOKEN is set, those requests must carry
  # "Authorization: Bearer <token>"; when it is not set, they stay open.
  def require_api_token
    expected = ENV["API_TOKEN"].presence
    return unless expected

    provided = request.authorization.to_s[/\ABearer (.+)\z/, 1].to_s
    return if ActiveSupport::SecurityUtils.secure_compare(provided, expected)

    response.headers["WWW-Authenticate"] = 'Bearer realm="audiomanager"'
    render json: { error: "Unauthorized" }, status: :unauthorized
  end
end
