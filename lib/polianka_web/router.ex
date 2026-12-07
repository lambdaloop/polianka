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
    plug PoliankaWeb.ViewOnly
    plug PoliankaWeb.HomeRedirect
    plug PoliankaWeb.HomeAuth
    plug PoliankaWeb.HomeRole
    plug PoliankaWeb.MachineGate
    plug :fetch_live_flash
    plug :put_root_layout, html: {PoliankaWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :login_required do
    plug PoliankaWeb.RequireLogin
  end

  # LiveDashboard can kill processes and its events are not covered by the view-only event gate,
  # so a read-only view cookie never gets the page (and so never the signed socket session).
  pipeline :no_view_cookie do
    plug :refuse_view_cookie
  end

  pipeline :topic_manager do
    plug PoliankaWeb.TopicRedirect
  end

  # hub pages lane: session-authed JSON API, report export, prometheus. Mutations need a same-origin
  # Origin/Referer (TS hub auth/web.py:9-11); a JSON body alone does not stop a cross-site form/fetch.
  pipeline :api_session do
    plug :fetch_session
    plug PoliankaWeb.HomeAuth
    plug PoliankaWeb.MachineGate
    plug PoliankaWeb.RequireLogin
    plug PoliankaWeb.SameOrigin
  end

  scope "/", PoliankaWeb do
    pipe_through :api_session
    get "/metrics", MetricsController, :index
    get "/n/:nid/report.json", ApiController, :report
    get "/api/tree", ApiController, :topics
    get "/api/topics", ApiController, :topics
    get "/api/topics/:tid", ApiController, :topic
    get "/api/topics/:tid/feed", ApiController, :feed
    get "/api/topics/:tid/asks", ApiController, :asks
    get "/api/inbox", ApiController, :inbox
    get "/api/nodes/:nid", ApiController, :node
    get "/api/nodes/:nid/transcript", ApiController, :transcript
    get "/home/api/read/:fun", HomeReadController, :show
    get "/api/nodes/:nid/access_timeline", ApiController, :access_timeline
    get "/api/topics/:tid/recovery/latest", ApiController, :recovery_latest
    post "/api/topics/:tid/recovery/apply", ApiController, :recovery_apply
    post "/api/nodes/:nid/recovery", ApiController, :recovery_row
    delete "/api/nodes/:nid", ApiController, :delete_session
    get "/api/hosts", ApiController, :hosts
    post "/api/hosts", ApiController, :add_host
    delete "/api/hosts/:alias", ApiController, :delete_host
  end

  scope "/", PoliankaWeb do
    pipe_through :api
    get "/health", HealthController, :show
    post "/api/pair/start", HostApiController, :pair_start
    post "/api/pair/poll", HostApiController, :pair_poll
    get "/api/blob/:sha", HostApiController, :blob
    put "/api/evals/:run_id", HostApiController, :evals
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

  scope "/" do
    pipe_through [:browser, :login_required, :no_view_cookie]
    live_dashboard "/dashboard", metrics: Polianka.Telemetry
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
    post "/api/dup_beacon", DupBeaconController, :create
    get "/frag/jobs/:nid", JobsController, :show
    get "/frag/start/:aid", StartCardController, :show
    post "/frag/start/:aid/answer", StartCardController, :answer
    get "/frag/spec/:aid", SpecCardController, :show
    post "/frag/spec/:aid/answer", SpecCardController, :answer
    get "/blob/:sha", BlobController, :show
    get "/blob/:sha/d/:kind", BlobController, :derivative
    get "/md/:sha", FullViewController, :md
    get "/frag/md/:sha", FullViewController, :md_frag
    get "/frag/text/:sha", FullViewController, :text_frag
    get "/frag/local/:nid", FullViewController, :local_frag
    get "/frag/toolcall/:nid/*eid", FullViewController, :toolcall
    get "/frag/toolcard/:nid/*eid", ToolCardController, :show

    # LiveView pages (phase 3); on_mount re-checks the RequireLogin session key on the socket
    live_session :authed,
      on_mount: [
        PoliankaWeb.LiveAuth,
        PoliankaWeb.HomeAuth,
        PoliankaWeb.MachineGate,
        PoliankaWeb.Sidebar,
        PoliankaWeb.Assets,
        PoliankaWeb.Ack
      ] do
      live "/", HomeLive
      live "/machine", MachineIndexLive
      # a full page load of /t/:tid 302s to the manager's session before any LiveView mounts
      scope "/" do
        pipe_through :topic_manager
        live "/t/:tid", TopicLive, :manager
      end

      live "/t/:tid/overview", TopicLive, :overview
      live "/t/:tid/results", ResultsLive
      live "/t/:tid/ledger", LedgerLive
      live "/t/:tid/watches", WatchesLive
      live "/t/:tid/recovery", RecoveryLive
      live "/t/:tid/sessions", StudioLive
      live "/t/:tid/studio", StudioLive
      live "/t/:tid/media", MediaLive
      live "/n/:nid", SessionLive, :show
      live "/n/:nid/report", ReportLive
      live "/n/:nid/sub/:sid", SubagentLive
      live "/search", SearchLive
      live "/inbox", InboxLive
      live "/needs", NeedsLive
      live "/monitors", MonitorsLive
      live "/findings", FindingsLive
      live "/findings/:tid", FindingsLive
      live "/findings/:tid/:nid", FindingsLive
      live "/loose", LooseLive
      live "/activity", ActivityLive
      # hub pages lane
      live "/settings", SettingsLive
      live "/archive", ArchiveLive
      live "/r/:rid", ResultLive
      live "/t/:tid/settings", TopicSettingsLive
      live "/t/:tid/cost", CostLive
      live "/t/:tid/grants", GrantsLive
      live "/t/:tid/build", PagesA.BuildLive
      live "/t/:tid/policies", PagesA.PoliciesLive
      live "/t/:tid/audit", PagesA.AuditLive
      live "/t/:tid/sandbox", PagesA.SandboxLive
      live "/t/:tid/subagents", SubagentsLive
      live "/t/:tid/digest", DigestLive
      live "/admin", AdminLive
      live "/prompts", PromptsLive
      live "/prompts/:hash", PromptsLive
      # hub pages B lane
      live "/compare", PagesB.CompareLive
      live "/metrics/view", PagesB.MetricsLive
      live "/n/:nid/doc/:doc", PagesB.DocLive
      live "/evals", PagesB.EvalsLive
      live "/evals/:topic/:run", PagesB.EvalsLive
      live "/diff/:sha", PagesB.DiffLive
    end
  end

  @doc false
  def refuse_view_cookie(conn, _) do
    if get_session(conn, :view_only) == true,
      do: conn |> send_resp(403, "read-only view") |> halt(),
      else: conn
  end
end
