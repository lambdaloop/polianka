defmodule PoliankaWeb.ExtHttp.Router do
  @moduledoc """
  `/ext/*` HTTP routes (mounted with `forward "/ext", PoliankaWeb.ExtHttp.Router` in the main router).
  No session, no CSRF: machines authenticate with a host bearer token (pairing routes are public).
  """
  use Phoenix.Router
  alias PoliankaWeb.ExtHttp.Controller, as: C

  pipeline :ext do
    plug :accepts, ["json"]
  end

  scope "/" do
    pipe_through :ext
    post "/pair/start", C, :pair_start
    post "/pair/poll", C, :pair_poll
    get "/topics", C, :topics
    get "/projects", C, :projects
    post "/host/revoke", C, :host_revoke
    post "/topics/:tid/archive", C, :topic_archive
    post "/topics/:tid/unarchive", C, :topic_unarchive
    post "/topics/:tid/rename", C, :topic_rename
    post "/sessions/:sid/archive", C, :session_archive
    post "/sessions/:sid/unarchive", C, :session_unarchive
    get "/blob/:sha", C, :blob
    put "/evals/:run_id", C, :evals
  end
end
