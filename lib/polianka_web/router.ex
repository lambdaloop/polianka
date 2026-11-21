defmodule PoliankaWeb.Router do
  use Phoenix.Router
  import Plug.Conn
  import Phoenix.Controller

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :login_required do
    plug PoliankaWeb.RequireLogin
  end

  scope "/", PoliankaWeb do
    pipe_through :api
    get "/health", HealthController, :show
  end

  scope "/", PoliankaWeb do
    pipe_through :browser
    get "/login", LoginController, :new
    post "/login", LoginController, :create
    post "/logout", LoginController, :delete
  end

  scope "/", PoliankaWeb do
    pipe_through [:browser, :login_required]
    get "/", StatusController, :index
  end
end
