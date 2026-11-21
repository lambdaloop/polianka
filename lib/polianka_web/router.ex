defmodule PoliankaWeb.Router do
  use Phoenix.Router

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", PoliankaWeb do
    pipe_through :api
    get "/health", HealthController, :show
  end
end
