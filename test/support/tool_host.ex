defmodule Polianka.Test.ToolHost do
  @moduledoc """
  Test harness for agent tool calls. Tool calls run inside the topic's `Polianka.Topic.Server`
  (see `Polianka.Tools.Dispatch`), so a tool test needs the topic runtime: the `Polianka.Topics`
  supervisor, PubSub, `Polianka.Core.Indexes`, an event store, an edge link core and a started topic.

  Call `boot/2` from a test or `setup` (it uses `start_supervised!`), then `topic/3` per topic.
  Not async: it sets the global `Polianka.Topic` and `:test_edge_core` app env.
  """
  import ExUnit.Callbacks
  alias Polianka.EdgeLink.Core
  alias Polianka.{EventStore, Topic}
  alias Polianka.EventStore.Reader
  alias Polianka.Tools.Dispatch

  @store :tool_host_store

  def store, do: @store

  @doc """
  Start the runtime under `dir`. Options: `:edge` (id of the forwarding edge, default "ws1", `nil` for none).
  Returns `%{store:, core:, edge:}`. Tool-call pushes to the edge arrive in the calling process as
  `{:pushed, frame}` (a "cmds" batch is split into one "cmd" frame per item).
  """
  def boot(dir, opts \\ []) do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    store_opts = [path: Path.join(dir, "core.db"), name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off]
    start_supervised!({EventStore, store_opts})

    unless Process.whereis(Polianka.Core.Indexes),
      do: start_supervised!({Polianka.Core.Indexes, store: @store, rebuild: false})

    prev = Application.get_env(:polianka, Polianka.Topic)
    prev_ack = Application.get_env(:polianka, :resume_ack_ms)
    cfg = [store: EventStore, store_name: @store, projection: Polianka.Projection, blobs: Polianka.Blobs]
    Application.put_env(:polianka, Polianka.Topic, cfg)
    Application.put_env(:polianka, :resume_ack_ms, 300)

    core = :tool_host_core
    start_supervised!(%{id: core, start: {Core, :start_link, [[name: core, store: @store]]}})
    Application.put_env(:polianka, :test_edge_core, core)

    on_exit(fn ->
      Application.delete_env(:polianka, :test_edge_core)
      restore_env(:resume_ack_ms, prev_ack)
      restore_env(Polianka.Topic, prev)
    end)

    edge = Keyword.get(opts, :edge, "ws1")

    if edge do
      me = self()
      pid = spawn(fn -> forward(me) end)
      {:ok, _} = Core.register(edge, pid, core)
    end

    %{store: @store, core: core, edge: edge}
  end

  defp restore_env(key, nil), do: Application.delete_env(:polianka, key)
  defp restore_env(key, val), do: Application.put_env(:polianka, key, val)

  defp forward(me) do
    receive do
      {:edge_push, f} ->
        gs =
          case f do
            %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd"))
            g -> [g]
          end

        for g <- gs, do: send(me, {:pushed, g})
        forward(me)

      _ ->
        forward(me)
    end
  end

  @doc """
  Start `topic` and announce it (topic.hello) with `root` as its root session.
  `extra` merges into the topic record (e.g. `settings:` or `folder:`); keys may be atoms.
  """
  def topic(topic, root, extra \\ %{}) do
    extra = Map.new(extra, fn {k, v} -> {to_string(k), v} end)
    rec = Map.merge(%{"id" => topic, "name" => topic, "root_session" => root, "host" => "h", "settings" => %{}}, extra)
    # every test starts the same topic ids again: do not let the restart budget (6 starts / 60 s) mark them errored
    Topic.clear_errored(topic)
    {:ok, _} = Topic.ensure_started(topic)
    hello = %{"id" => "hello_" <> topic, "type" => "topic.hello", "ts" => "2024-11-20T00:00:00Z", "node" => "h"}
    {:ok, _} = Topic.append(topic, [Map.put(hello, "payload", %{"topic" => rec})])
    topic
  end

  @doc "A tool_req frame; the req id is ULID-shaped with the call number `n` as suffix."
  def frame(n, tool, args, sid, topic, extra \\ %{}) do
    {args, base} = lili_start(tool, args, %{})

    base =
      Map.merge(base, %{
        "t" => "tool_req",
        "req_id" => req(n),
        "tool" => tool,
        "args" => args,
        "session_id" => sid,
        "cwd" => "/w"
      })

    base |> Map.put("topic", topic) |> Map.merge(extra)
  end

  @doc """
  Make every hub_spawn in the calling test Lili's Start on its card (actor human, start_card, start true), so tests
  about what a started session does need no start card. Tests of the start card itself don't call it.
  """
  def lili_starts do
    Application.put_env(:polianka, :test_lili_starts, true)
    ExUnit.Callbacks.on_exit(fn -> Application.delete_env(:polianka, :test_lili_starts) end)
    :ok
  end

  defp lili_start("hub_spawn", args, base) when is_map(args) do
    if Application.get_env(:polianka, :test_lili_starts),
      do: {Map.put_new(args, "start", true), base |> Map.put("actor", "human") |> Map.put("start_card", true)},
      else: {args, base}
  end

  defp lili_start(_tool, args, base), do: {args, base}

  def req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")

  @doc "Run a tool call through the dispatcher on the frame's edge (\"ws1\" unless the frame or `opts[:edge]` say otherwise)."
  def handle(frame, opts \\ []), do: Dispatch.handle(frame, Keyword.put_new(opts, :edge, frame["edge"] || "ws1"))

  @doc "Call number `n` of `tool` as session `sid` in `topic`. `extra` merges into the frame."
  def call(topic, n, tool, args, sid, extra \\ %{}),
    do: handle(frame(n, tool, args, sid, topic, extra))

  @doc "The topic's live projection."
  def projection(topic) do
    {:ok, proj} = Topic.projection_state(topic)
    proj
  end

  @doc "Events of `topic` after sequence `from`."
  def events(topic, from \\ 0), do: Reader.read(@store, topic, from, 1000) |> elem(1)

  def types(topic, from \\ 0), do: Enum.map(events(topic, from), & &1["type"])
  def last_seq(topic), do: Reader.last_seq(@store, topic)

  @doc "Stop the topic's server and start it again (it replays from the store and loses its caches)."
  def restart(topic) do
    pid = Topic.whereis(topic)
    ref = Process.monitor(pid)
    {:dictionary, dict} = Process.info(pid, :dictionary)
    cells = for {_, c, _, _} <- DynamicSupervisor.which_children(Polianka.Topics), do: c
    cell = Enum.find(Keyword.get(dict, :"$ancestors", []), &(&1 in cells))
    :ok = DynamicSupervisor.terminate_child(Polianka.Topics, cell)
    receive do: ({:DOWN, ^ref, _, _, _} -> :ok), after: (5_000 -> raise("topic did not stop"))
    Topic.clear_errored(topic)
    {:ok, pid} = Topic.ensure_started(topic)
    pid
  end
end
