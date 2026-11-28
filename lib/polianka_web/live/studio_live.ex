defmodule PoliankaWeb.StudioLive do
  @moduledoc """
  /t/:tid/sessions?pace=together|solo|tending : the topic's sessions with one Pace setting (default together,
  the sessions that work turn by turn with Lili), from Read.topic/1. `/t/:tid/studio` is the old address of the
  same page and still works for old links. The module name is kept for the same reason.
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic, :tid]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias Polianka.Settings
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    pace = (is_map(params) && params["pace"]) || (is_map(session) && session["pace"]) || nil
    pace = if pace in Settings.paces(), do: pace, else: "together"

    {:ok,
     socket
     |> assign(tid: tid, pace: pace, load_error: nil, page_title: "Sessions · pace #{pace}")
     |> Pages.assign_read(:topic, :topic, [tid, [slim: true]], %{})}
  end

  @doc "The sessions of a topic whose Pace setting is `pace` (rows without stored settings map via their legacy type)."
  def with_pace(topic, pace) do
    Enum.filter(g(topic, :sessions) || [], fn s ->
      row = %{"mode" => g(s, :mode), "settings" => g(s, :settings)}
      Settings.of_row(row)["pace"] == pace
    end)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div id="studio">
      <div class="crumbs"><a href={"/t/#{@tid}"}>{Pages.topic_title(@topic, @tid)}</a> › sessions</div>
      <h1>Sessions · pace {@pace}</h1>
      <nav class="subnav" aria-label="Pace">
        <a :for={p <- Settings.paces()} href={"/t/#{@tid}/sessions?pace=#{p}"} class={p == @pace && "on"}>{p}</a>
      </nav>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <div :for={s <- with_pace(@topic, @pace)} class="tree-row" id={"st-#{g(s, :id)}"}>
        <a href={"/n/#{g(s, :id)}"}><span class="name">{g(s, :title) || g(s, :name) || g(s, :id)}</span></a>
        <span class="detail">{g(s, :status)} · {ago(g(s, :updated_at))}</span>
      </div>
      <p :if={with_pace(@topic, @pace) == []} class="muted">No sessions with pace {@pace} in this topic.</p>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
