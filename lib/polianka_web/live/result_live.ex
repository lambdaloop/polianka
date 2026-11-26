defmodule PoliankaWeb.ResultLive do
  @moduledoc "/r/:rid : one result permalink (TS /r/{rid}); links to its topic results page."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(params, session, socket) do
    rid = Pages.param(params, session, "rid")
    {:ok, socket |> assign(rid: rid, page_title: "Result") |> Pages.assign_read(:r, :result, [rid], nil)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || (@r && @r["topic"])}>
    <div id="result">
      <p :if={assigns[:load_error]} class="banner small" id="load-error">Result {@rid} not found.</p>
      <div :if={@r} class="card" id={"r-#{@rid}"}>
        <h1>{g(@r, :title) || @rid}</h1>
        <div class="small muted">{g(@r, :kind)} · {g(@r, :status)} · {ago(g(@r, :created_at))}
          · <a href={"/t/#{@r["topic"]}/results"}>all results</a>
          <a :if={g(@r, :session)} href={"/n/#{g(@r, :session)}"}>· session</a></div>
        <pre :if={g(@r, :summary) || g(@r, :body)}>{g(@r, :summary) || g(@r, :body)}</pre>
      </div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
