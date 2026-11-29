defmodule PoliankaWeb.Presence do
  @moduledoc """
  Web-view presence (TS hub.py presence_visible / tick_presence, 01 §4.6). Pages heartbeat
  `POST /api/nodes/:nid/visible {visible, view}` every 30 s while visible; a view that has been
  visible for more than `web_view_after_s` (60) makes the hub send `presence_ping {node, cause: "web_view"}`
  to that node at most every `ping_every_s` (60). A view silent for 45 s is dropped. Offline topics are
  skipped (non-queueable op). In memory only.
  """
  use GenServer
  alias PoliankaWeb.Read

  @tick_ms 5_000
  @stale_s 45
  @ping_ms 10_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Record a heartbeat (or `visible: false`) for `{node, view}`. No-op when the tracker isn't running."
  def visible(node, visible?, view, server \\ __MODULE__, t \\ nil) do
    if GenServer.whereis(server), do: GenServer.cast(server, {:visible, node, visible?, to_string(view), t || now()})
    :ok
  end

  @doc "Run one presence tick at `t` (seconds); returns the nodes pinged."
  def tick(server \\ __MODULE__, t \\ nil), do: GenServer.call(server, {:tick, t || now()}, 15_000)

  def views(server \\ __MODULE__), do: GenServer.call(server, :views, 5_000)

  @impl true
  def init(opts) do
    st = %{
      views: %{},
      last_ping: %{},
      after_s: opts[:web_view_after_s] || Polianka.Config.get(:web_view_after_s),
      every_s: opts[:ping_every_s] || Polianka.Config.get(:ping_every_s),
      ping: opts[:ping] || (&__MODULE__.ping/1),
      auto: Keyword.get(opts, :auto_tick, true)
    }

    if st.auto, do: Process.send_after(self(), :tick, @tick_ms)
    {:ok, st}
  end

  @impl true
  def handle_cast({:visible, node, false, view, _t}, st),
    do: {:noreply, %{st | views: Map.delete(st.views, {node, view})}}

  def handle_cast({:visible, node, true, view, t}, st) do
    views = Map.update(st.views, {node, view}, %{since: t, last_hb: t}, &%{&1 | last_hb: t})
    {:noreply, %{st | views: views}}
  end

  @impl true
  def handle_call({:tick, t}, _from, st) do
    {out, st} = do_tick(st, t)
    {:reply, out, st}
  end

  def handle_call(:views, _from, st), do: {:reply, st.views, st}

  @impl true
  def handle_info(:tick, st) do
    {_, st} = do_tick(st, now())
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, st}
  end

  defp do_tick(st, t) do
    views = Map.reject(st.views, fn {_, v} -> t - v.last_hb > @stale_s end)

    by_node =
      Enum.reduce(views, %{}, fn {{node, _}, v}, acc ->
        if t - v.since > st.after_s, do: Map.update(acc, node, v, &if(v.since < &1.since, do: v, else: &1)), else: acc
      end)

    due = for {node, _} <- by_node, st.last_ping[node] == nil or t - st.last_ping[node] >= st.every_s, do: node
    out = ping_all(due, st.ping)
    {out, %{st | views: views, last_ping: Enum.reduce(out, st.last_ping, &Map.put(&2, &1, t))}}
  end

  # pings run side by side, not one after another: a slow topic must not hold up the others (or this process)
  defp ping_all(nodes, ping) do
    nodes
    |> Task.async_stream(fn node -> {node, ping.(node)} end,
      max_concurrency: 8,
      timeout: @ping_ms,
      on_timeout: :kill_task
    )
    |> Enum.flat_map(fn
      {:ok, {node, :ok}} -> [node]
      _ -> []
    end)
  end

  # presence_ping is non-queueable: an offline topic answers {:error, :offline_node} and is skipped (TS: "never queued")
  # public so the default is an external capture: a local fun in state breaks after two hot loads
  @doc false
  def ping(node) do
    with {:ok, tid} <- Read.topic_of(node),
         {:ok, _} <- Read.ensure_topic(tid),
         {:ok, _} <-
           Polianka.Topic.command(tid, %{
             "op" => "presence_ping",
             "args" => %{"node" => node, "cause" => "web_view"},
             "node" => node,
             "actor" => "human",
             "via" => "web"
           }) do
      :ok
    else
      _ -> :error
    end
  catch
    :exit, _ -> :error
  end

  defp now, do: System.monotonic_time(:millisecond) / 1000
end

defmodule PoliankaWeb.PresenceController do
  @moduledoc "POST /api/nodes/:nid/visible (TS routes.py api_visible)."
  use Phoenix.Controller, formats: []

  def visible(conn, %{"nid" => nid} = p) do
    v =
      case p["visible"] do
        b when is_boolean(b) -> b
        nil -> true
        s -> String.downcase(to_string(s)) in ["true", "1"]
      end

    view = p["view"] || Plug.Conn.get_session(conn, "user") || "web"
    PoliankaWeb.Presence.visible(nid, v, view)
    Task.Supervisor.start_child(Polianka.Tasks, fn -> PoliankaWeb.Visits.record(nid, v) end)
    Plug.Conn.send_resp(conn, 204, "")
  end
end
