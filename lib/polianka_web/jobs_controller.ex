defmodule PoliankaWeb.JobsController do
  @moduledoc "GET /frag/jobs/:nid : the jobs popover of one session (TS frag_jobs -> _jobs_pop.html), a <dialog> fragment."
  use Phoenix.Controller, formats: [:html]
  alias PoliankaWeb.Read.Jobs

  def show(conn, %{"nid" => nid}) do
    case Jobs.pop(nid) do
      {:ok, j} ->
        html =
          Phoenix.HTML.Safe.to_iodata(
            PoliankaWeb.Components.Jobs.pop(%{jobs: j, on_close: nil, tid: nil, __changed__: nil})
          )

        conn
        |> put_resp_content_type("text/html")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, html)

      {:error, _} ->
        send_resp(conn, 404, "not found")
    end
  end
end
