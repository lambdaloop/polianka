defmodule PoliankaWeb.MachineIndexLive do
  @moduledoc """
  `/machine` on a machine's pages endpoint (spec c15 §1, lane L2): the topics this machine homes (and whether
  it serves their pages now), its own open cards (each topic's open asks, asked of the topic's node over its
  `cli.sock`, reloaded on every change hint of a homed topic; a node that does not run is marked so), and the last copy of the hub's topic index this machine holds (`topic_home` records),
  so it is usable while the hub is down. Topic pages stay on the hub (only the session page's reads have a home
  version, and `PoliankaWeb.MachineGate` sends `/t/...` there), so topics link there.
  """
  use Phoenix.LiveView
  alias Polianka.Machine.Pages
  alias Polianka.Records.Store

  @impl true
  def mount(_p, _s, socket) do
    if connected?(socket),
      do: Enum.each(Pages.topics(), &Phoenix.PubSub.subscribe(Polianka.PubSub, Pages.hint_topic(&1)))

    {:ok, socket |> assign(page_title: "This machine") |> load()}
  end

  defp load(socket) do
    host = Pages.host()
    # each call is bounded by Pages.call_ms; the stream timeout is a backstop that marks the topic down
    homed =
      Pages.topics()
      |> Task.async_stream(&topic(&1, host),
        timeout: Pages.call_ms() + 1_000,
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Enum.map(fn
        {:ok, t} -> t
        {:exit, {tid, why}} -> topic_down(tid, {:exit, why})
      end)

    assign(socket, host: host, homed: homed, index: index())
  end

  defp topic_down(tid, why) do
    Pages.log(tid, why)
    %{id: tid, serves: false, cards: [], down: true}
  end

  # one call to the topic's node for both
  defp topic(tid, host) do
    case Pages.call(tid, {:index, host}) do
      {:ok, %{serves: s, cards: c}} ->
        %{id: tid, serves: s, cards: c, down: false}

      {:error, why} ->
        Pages.log(tid, why)
        %{id: tid, serves: false, cards: [], down: why == :node_down}
    end
  end

  # the hub's topic index as this machine last copied it: one `topic_home` record per topic
  defp index do
    case Polianka.Machine.Agent.store() do
      nil ->
        []

      st ->
        st |> Store.list(kind: "topic_home", half: "wanted") |> Enum.map(&%{id: &1.id, home: (&1.data || %{})["home"]})
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:machine_index_live_index, kind, reason, [])
  end

  defp hub(path), do: String.trim_trailing(Polianka.Config.get(:page_hub_url) || "", "/") <> path

  @impl true
  def handle_info({:page_tick, :hint, _tid}, s), do: {:noreply, load(s)}
  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app tab={nil}>
    <div id="machine-index">
      <div class="page-head"><div><h1>This machine</h1><span class="small muted">{@host}</span></div></div>
      <h2>Topics homed here</h2>
      <div :for={t <- @homed} class="card" id={"homed-#{t.id}"}>
        <a href={hub("/t/#{t.id}/overview")}><strong>{t.id}</strong></a>
        <span :if={t.down} class="small warn" id={"down-#{t.id}"}>topic node not running</span>
        <span :if={!t.down} class="small muted">{if t.serves, do: "pages served here", else: "pages served by the hub"}</span>
        <ul :if={t.cards != []} class="small">
          <li :for={c <- t.cards} id={"card-#{c["id"]}"}>
            <a href={"/n/#{c["node"] || c["session"]}"}>{c["title"] || c["question"] || c["id"]}</a>
          </li>
        </ul>
      </div>
      <p :if={@homed == []} class="muted" id="no-homed">No topic is homed on this machine.</p>
      <h2>Hub topic index (last copy)</h2>
      <ul id="hub-index" class="small">
        <li :for={t <- @index} id={"index-#{t.id}"}>{t.id} <span class="muted">{t.home}</span></li>
      </ul>
      <p :if={@index == []} class="muted">No copy of the hub's topic index.</p>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
