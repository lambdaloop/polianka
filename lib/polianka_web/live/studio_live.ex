defmodule PoliankaWeb.StudioLive do
  @moduledoc "/t/:tid/studio : the topic's studio-mode sessions (turns to compare), from Read.topic/1."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic, :tid]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")

    {:ok,
     socket
     |> assign(tid: tid, load_error: nil, page_title: "Studio")
     |> Pages.assign_read(:topic, :topic, [tid, [slim: true]], %{})}
  end

  def studio(topic), do: Enum.filter(g(topic, :sessions) || [], &(g(&1, :mode) == "studio"))

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div id="studio">
      <div class="crumbs"><a href={"/t/#{@tid}"}>{Pages.topic_title(@topic, @tid)}</a> › studio</div>
      <h1>Studio</h1>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <div :for={s <- studio(@topic)} class="tree-row" id={"st-#{g(s, :id)}"}>
        <a href={"/n/#{g(s, :id)}"}><span class="name">{g(s, :title) || g(s, :name) || g(s, :id)}</span></a>
        <span class="detail">{g(s, :status)} · {ago(g(s, :updated_at))}</span>
      </div>
      <p :if={studio(@topic) == []} class="muted">No studio sessions in this topic.</p>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
