defmodule PoliankaWeb.Router do
  use Phoenix.Router
  import Plug.Conn
  import Phoenix.Controller
  import Phoenix.LiveView.Router
  import Phoenix.LiveDashboard.Router

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {PoliankaWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :login_required do
    plug PoliankaWeb.RequireLogin
  end

  forward "/ext", PoliankaWeb.ExtHttp.Router

  scope "/", PoliankaWeb do
    pipe_through :api
    get "/health", HealthController, :show
  end

  scope "/", PoliankaWeb do
    pipe_through :browser
    get "/login", LoginController, :new
    post "/login", LoginController, :create
    post "/logout", LoginController, :delete
    get "/sw.js", PwaController, :sw
    get "/manifest.webmanifest", PwaController, :manifest
    get "/offline", PwaController, :offline
  end

  scope "/", PoliankaWeb do
    pipe_through [:browser, :login_required]
    get "/status", StatusController, :index
    get "/pair", PairController, :index
    get "/pair/:code", PairController, :show
    post "/pair/:code/approve", PairController, :approve
    post "/pair/:code/deny", PairController, :deny
    get "/table/:sha", TableController, :show
    get "/api/table/:sha", TableController, :api
    get "/api/search", SearchController, :index
    post "/api/uploads", UploadController, :create
    patch "/api/uploads/:uid", UploadController, :chunk
    post "/api/nodes/:nid/visible", PresenceController, :visible
    get "/frag/jobs/:nid", JobsController, :show
    get "/frag/start/:aid", StartCardController, :show
    post "/frag/start/:aid/answer", StartCardController, :answer
    get "/frag/spec/:aid", SpecCardController, :show
    post "/frag/spec/:aid/answer", SpecCardController, :answer
    get "/blob/:sha", BlobController, :show
    get "/blob/:sha/d/:kind", BlobController, :derivative
    live_dashboard "/dashboard", metrics: Polianka.Telemetry

    # LiveView pages (phase 3); on_mount re-checks the RequireLogin session key on the socket
    live_session :authed, on_mount: [PoliankaWeb.LiveAuth, PoliankaWeb.Sidebar, PoliankaWeb.Assets] do
      live "/", HomeLive
      live "/t/:tid", TopicLive, :manager
      live "/t/:tid/overview", TopicLive, :overview
      live "/t/:tid/results", ResultsLive
      live "/t/:tid/ledger", LedgerLive
      live "/t/:tid/watches", WatchesLive
      live "/t/:tid/studio", StudioLive
      live "/t/:tid/media", MediaLive
      live "/n/:nid", SessionLive, :show
      live "/n/:nid/report", ReportLive
      live "/search", SearchLive
      # hub pages lane
      live "/settings", SettingsLive
      live "/archive", ArchiveLive
      live "/r/:rid", ResultLive
      live "/t/:tid/settings", TopicSettingsLive
    end
  end
end
