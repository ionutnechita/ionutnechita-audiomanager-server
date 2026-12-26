# Answers for errors, including those Rails turns a request down with before
# any controller runs (config.exceptions_app sends them to the routes).
#
# A bare controller: the request that ends up here may be one whose body or
# parameters cannot be read, and everything a full controller does around an
# action (logging the parameters, wrapping them) would fail on it again.
class ErrorsController < ActionController::Metal
  def not_found
    render_error(404, "Resource not found")
  end

  def internal_error
    render_error(500, "Internal server error")
  end

  # Any other error status, under its standard name. The status is part of
  # the path, so no parameter has to be read for it.
  def show
    status = request.path_parameters[:status].to_i
    message = Rack::Utils::HTTP_STATUS_CODES[status]
    return not_found unless message

    render_error(status, message)
  end

  private

  def render_error(status, message)
    self.status = status
    self.content_type = "application/json; charset=utf-8"
    self.response_body = { error: message, status: status }.to_json
  end
end
