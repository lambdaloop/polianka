defmodule PoliankaWeb.CostLive do
  @moduledoc "/t/:tid/cost: per-session cost and model, totals by model (hub cost page, row 16)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.TopicLive

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    if connected?(socket), do: Pages.subscribe("topic:" <> tid)

    socket = socket |> assign(tid: tid, load_error: nil) |> Pages.assign_read(:topic, :topic, [tid, [slim: true]], %{})
    {:ok, assign(socket, :page_title, "Cost · " <> Pages.topic_title(socket.assigns.topic, tid))}
  end

  @impl true
  def handle_info({:events, _}, socket),
    do: {:noreply, Pages.assign_read(socket, :topic, :topic, [socket.assigns.tid, [slim: true]], socket.assigns.topic)}

  def handle_info(_, socket), do: {:noreply, socket}

  @doc "Sessions sorted by cost (highest first), each with a number cost."
  def rows(sessions) do
    sessions
    |> Enum.map(&Map.put(&1, "cost", num(g(&1, :cost_usd))))
    |> Enum.sort_by(& &1["cost"], :desc)
  end

  @doc "`[{model, cost, count}]` highest first."
  def by_model(sessions) do
    sessions
    |> Enum.group_by(&(g(&1, :model) || "unknown"))
    |> Enum.map(fn {m, l} -> {m, l |> Enum.map(&num(g(&1, :cost_usd))) |> Enum.sum(), length(l)} end)
    |> Enum.sort_by(&elem(&1, 1), :desc)
  end

  defp num(n) when is_number(n), do: n
  defp num(_), do: 0

  @impl true
  def render(assigns) do
    sessions = g(assigns.topic, :sessions) || []

    assigns =
      assign(assigns,
        rows: rows(sessions),
        models: by_model(sessions),
        total: TopicLive.cost(g(assigns.topic, :topic) || %{}, sessions)
      )

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div class="topic-page" id="cost-page">
      <div class="page-head">
        <h1>Cost</h1>
        <div class="sub"><a href={"/t/#{@tid}/overview"}>{Pages.topic_title(@topic, @tid)}</a> · total <strong id="cost-total">{TopicLive.usd(@total)}</strong></div>
      </div>
      <p :if={assigns[:load_error]} class="banner small" id="load-error">{assigns[:load_error]}</p>
      <h3>By model</h3>
      <table class="tbl" id="cost-models">
        <tr><th>Model</th><th>Sessions</th><th>Cost</th></tr>
        <tr :for={{m, c, n} <- @models}><td>{m}</td><td>{n}</td><td>{TopicLive.usd(c)}</td></tr>
      </table>
      <h3>Sessions</h3>
      <table class="tbl" id="cost-sessions">
        <tr><th>Session</th><th>Settings</th><th>Model</th><th>Status</th><th>Cost</th></tr>
        <tr :for={s <- @rows}>
          <td><a href={"/n/#{g(s, :id)}"}>{g(s, :title) || g(s, :name) || g(s, :id)}</a></td>
          <td>{Polianka.Settings.summary(Polianka.Settings.of_row(%{"mode" => g(s, :mode), "settings" => g(s, :settings)}))}</td><td>{g(s, :model)}</td><td>{g(s, :status)}</td><td>{TopicLive.usd(s["cost"])}</td>
        </tr>
      </table>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
