defmodule Polianka.E2E.NativeTopicTest do
  @moduledoc """
  Native topic end to end (spec §3, §5, §7): core + edge in one node, linked over the
  EdgeLink loopback (`/ws/edge` on a spare port). No TS ext.

    1. `Polianka.Topic.create/2` -> manager spawn routed to the edge -> `Edge.Runtime`
       starts the manager on a private jcode daemon (fake LLM).
    2. Actions `rpc` prompt (Topic.Server native routing) -> manager calls `hub_post`
       (lands as `post.created`) and `hub_spawn` (worker spawn routed back to the edge).
    3. The worker's task card makes it call `hub_ask`; the ask is answered from Actions
       (`answer_ask`), and the worker's next LLM turn sees `[polianka answer]`.
    4. `kill` the worker, `complete_session` the manager.

  Run: PE_JCODE_BIN=... e2e/run_isolated.sh e2e/native_topic/native_topic_test.exs
  """
  use ExUnit.Case, async: false

  alias Polianka.{Topic, EventStore}
  alias Polianka.EventStore.Reader
  alias Polianka.EdgeLink.{Core, Client}
  alias Polianka.Core.ToolHandler
  alias Polianka.Edge.Runtime

  @moduletag :e2e
  @moduletag timeout: 300_000
  @root Path.expand("../..", __DIR__)
  @edge "e2e-native-edge"
  @token "tok-e2e-native"

  setup_all do
    for {name, spec} <- [
          {Polianka.Registry, {Registry, keys: :unique, name: Polianka.Registry}},
          {Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}},
          {Polianka.Sessions, {DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one}},
          {Polianka.Topics, {DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one}},
          {Polianka.PubSub, {Phoenix.PubSub, name: Polianka.PubSub}}
        ],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    :ok
  end

  setup do
    dir = Path.join("/tmp/pe-run", "native-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    # fake LLM
    llm_log = Path.join(dir, "llm.jsonl")
    llm =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary, :exit_status, {:line, 4096},
        args: [Path.join(@root, "e2e/native_topic/fake_llm_native.py"), "0"],
        env: [{~c"FAKE_LLM_LOG", String.to_charlist(llm_log)}]
      ])

    port = receive do {^llm, {:data, {:eol, p}}} -> String.trim(p) after 10_000 -> flunk("fake llm") end
    {:os_pid, llm_pid} = Port.info(llm, :os_pid)

    # core: event store, edge link core (default name: hub_spawn and Topic.create route through it), tool handler
    store = :"e2e_native_store_#{System.unique_integer([:positive])}"
    start_supervised!({EventStore, path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off})
    Application.put_env(:polianka, Polianka.Topic, store: EventStore, store_name: store, projection: Polianka.Projection, blobs: Polianka.Blobs)
    Application.put_env(:polianka, :ext_hosts, %{@token => @edge})
    Polianka.Topic.HostAuth.reload()
    start_supervised!({Core, name: Core, store: store})
    start_supervised!({ToolHandler, name: ToolHandler, store: store})

    web =
      start_supervised!(
        {Bandit, plug: {PoliankaWeb.EdgeSocket, [core: Core, idle_ms: 30_000, tool_opts: [tool_handler: ToolHandler]]},
         port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, ws_port}} = ThousandIsland.listener_info(web)

    # edge: runtime (command handler) + link client (default names: Session.Server and Tools.Ctx use them)
    home = Path.join(dir, "home")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "config.toml"), config(port))
    run = Path.join(dir, "run")

    start_supervised!(
      {Runtime,
       root: Path.join(dir, "edge"), edge: @edge, home: home, run: run, cwd: Path.join(dir, "work"),
       jcode_bin: System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/versions/657d20bdc/jcode"),
       session_opts: [connect_ms: 30_000]}
    )

    File.mkdir_p!(Path.join(dir, "work"))

    start_supervised!(
      {Client,
       name: Client, url: "ws://127.0.0.1:#{ws_port}/ws/edge", token: @token, edge: @edge,
       db: Path.join(dir, "edge.db"), ping_ms: 1_000, dead_ms: 10_000, backoff_ms: 50, backoff_max_ms: 500,
       command_handler: Runtime.handler()}
    )

    on_exit(fn ->
      System.cmd("kill", ["#{llm_pid}"])
      Polianka.Jcode.Daemon.reap(run)
      Application.delete_env(:polianka, :ext_hosts)
    end)

    {:ok, dir: dir, store: store, llm_log: llm_log}
  end

  test "create -> manager hub_post + hub_spawn -> worker ask answered -> kill/complete", c do
    diag = fn -> diag(c) end

    {:ok, %{topic: t, manager: m}} = Topic.create("Native e2e", host: @edge)

    # 1. the manager session starts on the edge
    wait(fn -> live?(m) end, 60_000, "manager live", diag)
    wait(fn -> has?(c, t, "session.status", m) end, 20_000, "manager session.status on core", diag)

    # 2. Actions rpc prompt goes over EdgeLink (native routing), the manager posts and spawns
    worker_task = ~s(call hub_ask {"takeaway": "Pick a color", "options": ["red", "blue"]})
    spawn_args = JSON.encode!(%{"name" => "w1", "role" => "worker", "task" => worker_task})

    {:ok, cmd} =
      Topic.command(t, %{"op" => "rpc", "node" => m, "actor" => "human", "via" => "e2e",
        "args" => %{"rpc" => %{"type" => "prompt", "message" => ~s(call hub_post {"takeaway": "native hello"})}}})

    {:ok, done} = Topic.await_command(t, cmd["id"], 30_000)
    assert done["status"] == "ok", inspect(done)
    wait(fn -> has?(c, t, "post.created") end, 60_000, "post.created", diag)

    {:ok, cmd2} =
      Topic.command(t, %{"op" => "rpc", "node" => m, "args" => %{"rpc" => %{"type" => "prompt", "message" => "call hub_spawn " <> spawn_args}}})

    {:ok, done2} = Topic.await_command(t, cmd2["id"], 30_000)
    assert done2["status"] == "ok", inspect(done2)

    w = wait(fn -> Runtime.sessions() |> Map.keys() |> Enum.find(&(&1 != m)) end, 60_000, "worker registered on edge", diag)
    wait(fn -> live?(w) end, 60_000, "worker live", diag)

    # 3. the worker runs its task card turn: hub_ask -> ask on the core
    ask = wait(fn -> event(c, t, "ask.created") end, 60_000, "ask.created", diag)
    ask_id = get_in(ask, ["payload", "ask", "id"]) || get_in(ask, ["payload", "id"]) || ask["node"]

    {:ok, cmd3} = Topic.command(t, %{"op" => "answer_ask", "node" => w, "args" => %{"ask" => ask_id, "text" => "blue"}})
    {:ok, done3} = Topic.await_command(t, cmd3["id"], 30_000)
    assert done3["status"] == "ok", inspect(done3)
    wait(fn -> File.exists?(c.llm_log) and File.read!(c.llm_log) =~ "Lili answered" end, 60_000, "answer reached the worker LLM", diag)

    # 4. kill the worker, complete the manager
    {:ok, k} = Topic.command(t, %{"op" => "kill", "node" => w, "args" => %{"node" => w}})
    {:ok, kd} = Topic.await_command(t, k["id"], 30_000)
    assert kd["status"] == "ok", inspect(kd)
    wait(fn -> has?(c, t, "session.stopped", w) end, 30_000, "worker session.stopped", diag)

    {:ok, cc} = Topic.command(t, %{"op" => "complete_session", "node" => m, "args" => %{"node" => m, "outcome" => "done"}})
    {:ok, ccd} = Topic.await_command(t, cc["id"], 30_000)
    assert ccd["status"] == "ok", inspect(ccd)
    wait(fn -> has?(c, t, "session.completed", m) end, 30_000, "manager session.completed", diag)
    refute live?(m) or live?(w)
  end

  # ------------------------------------------------------------ helpers

  defp live?(id) do
    match?(%{status: s} when s in [:idle, :busy, :waiting_ask], (try do Polianka.Session.Server.info(id) catch _, _ -> nil end))
  end

  defp events(c, t), do: (case Reader.read(c.store, t, 0, 5000) do {:ok, l} -> l; l when is_list(l) -> l; _ -> [] end)
  defp event(c, t, type), do: Enum.find(events(c, t), &(&1["type"] == type))
  defp has?(c, t, type), do: event(c, t, type) != nil
  defp has?(c, t, type, node), do: Enum.any?(events(c, t), &(&1["type"] == type and &1["node"] == node))

  defp diag(c) do
    log = if File.exists?(c.llm_log), do: File.read!(c.llm_log) |> String.split("\n") |> Enum.take(-8) |> Enum.join("\n"), else: "(no llm log)"
    "sessions: #{inspect(Runtime.sessions(), limit: 20)}\nllm tail:\n#{log}"
  end

  defp config(port) do
    """
    [provider]
    default_provider = "fake"
    default_model = "fake"

    [providers.fake]
    type = "openai-compatible"
    base_url = "http://127.0.0.1:#{port}/v1"
    auth = "none"
    default_model = "fake"
    requires_api_key = false

    [[providers.fake.models]]
    id = "fake"
    """
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp wait(f, ms, what, diag) do
    dl = now() + ms
    loop = fn loop ->
      case f.() do
        v when v not in [nil, false] -> v
        _ -> if now() > dl, do: flunk("timed out waiting for #{what}\n#{diag.()}"), else: (Process.sleep(50); loop.(loop))
      end
    end
    loop.(loop)
  end
end
