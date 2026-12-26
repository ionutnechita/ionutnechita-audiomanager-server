Rails.application.routes.draw do
  get "errors/not_found"
  get "errors/internal_error"
  get "hello/index"
  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # Defines the root path route ("/")
  # root "posts#index"

  get "hello", to: "hello#index"

  match "/404", to: "errors#not_found", via: :all
  match "/500", to: "errors#internal_error", via: :all
  # Every other error Rails answers on its own (400 for a body or parameter
  # it cannot read, 405, 406, ...): config.exceptions_app sends them here.
  match "/:status", to: "errors#show", via: :all, constraints: { status: /[45]\d\d/ }

  namespace :api do
    # Routes for tracks
    resources :tracks, only: [ :index ]
    post "/tracks/rescan", to: "tracks#rescan"

    # Routes for DASH
    post "/prepare-dash", to: "dash#prepare_dash"
    get "/status/:id", to: "dash#status"

    get "/stream/:id", to: "dash#stream"
  end

  # Route for serving DASH files. Rack::Files resolves the requested path inside
  # the DASH directory only (no "..", no absolute paths), sets the Content-Type
  # from the extension and supports HEAD and Range requests.
  get "/dash/*path", format: false, to: proc { |env|
    # A relative DASH directory is relative to the application directory, as
    # it is for the conversion that writes the files.
    files = Rack::Files.new(Rails.root.join(Rails.configuration.dash_config.dash_dir).to_s)
    status, headers, body = files.call(env.merge("PATH_INFO" => env["PATH_INFO"].delete_prefix("/dash")))
    # Answer misses here instead of letting the router cascade to a routing error.
    headers.delete("x-cascade")
    [ status, headers, body ]
  }

  # Route for root (will serve index.html from the public directory)
  root to: proc { |env|
    [ 200, { "Content-Type" => "text/html" }, [ File.read(Rails.root.join("public", "index.html")) ] ]
  }
end
