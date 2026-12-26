# Be sure to restart your server when you modify this file.

# Handle Cross-Origin Resource Sharing (CORS) so that a frontend served from
# another origin can call the API and fetch DASH files.
#
# All origins are allowed by default. Set CORS_ORIGINS to a comma-separated
# list (for example "https://player.example.com,http://localhost:5173") to
# restrict browser access to those origins.

# Read more: https://github.com/cyu/rack-cors

cors_origins = ENV.fetch("CORS_ORIGINS", "*").split(",").map(&:strip).reject(&:empty?)
cors_origins = [ "*" ] if cors_origins.empty?

Rails.application.config.middleware.insert_before 0, Rack::Cors do
  allow do
    origins(*cors_origins)

    resource "*",
      headers: :any,
      methods: [ :get, :post, :options, :head ],
      # Lets a player on another origin read the size of a paginated track list
      expose: [ "X-Total-Count" ]
  end
end
