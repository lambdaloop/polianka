defmodule Polianka.E2E.AccessBoundaryTest do
  @moduledoc """
  Option E on a real jcode daemon (fake LLM, no sandbox: nested bwrap is unusable in CI sandboxes):
  an allowed `hub_access_request` applies at the next tool call. While the worker's first tool
  call runs, Lili's allow reaches the edge runtime; the daemon restart waits for that call to
  return (it is not cut), then happens at the gate of the next call, before the old daemon runs
  it (and before the turn ends), and the grant note reaches the new daemon's LLM.

  Run: PE_JCODE_BIN=... mix test --include e2e e2e/access_boundary/access_boundary_test.exs
  """
  use ExUnit.Case, async: false
  require Logger

  alias Polianka.{Topic, EventStore}
  alias Polianka.EventStore.Reader
  alias Polianka.EdgeLink.{Core, Client}
  alias Polianka.Core.ToolHandler
  alias Polianka.Edge.Runtime

  @moduletag :e2e
  @moduletag timeout: 300_000
  @root Path.expand("../..", __DIR__)
  @edge "e2e-accb-edge"
  @token "tok-e2e-accb"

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
    dir = Path.join(Path.join(System.tmp_dir!(), "pe-run"), "accb-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    # fake LLM
    llm_log = Path.join(dir, "llm.jsonl")
    llm =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary, :exit_status, {:line, 4096},
        args: [Path.join(@root, "e2e/access_boundary/fake_llm_seq.py"), "0"],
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

    {:ok, dir: dir, store: store, llm_log: llm_log, run: run}
  end

  test "an allowed access request applies at the next tool call: the running tool finishes, the next one runs only after the restart", c do
    diag = fn -> diag(c) end
    m0 = Path.join(c.dir, "m0"); m1 = Path.join(c.dir, "m1"); m2 = Path.join(c.dir, "m2")
    {:ok, %{topic: t, manager: m}} = Topic.create("Access boundary e2e", host: @edge)
    wait(fn -> live?(m) end, 60_000, "manager live", diag)

    # the worker's task: a long tool call, then a second one
    # bash is disabled in this jcode; ipython writes a ns timestamp.
    # jcode backgrounds an ipython call after 3s (the tool then counts as done), so the running call stays under 3s
    py = fn f -> "import time; open(#{inspect(f)}, 'w').write(str(time.time_ns()))" end
    task = Enum.join([
      "call ipython " <> JSON.encode!(%{"code" => py.("#{m0}") <> "; import time as _t; _t.sleep(2.5); " <> py.("#{m1}")}),
      "call ipython " <> JSON.encode!(%{"code" => py.("#{m2}")})
    ], "\n")
    # the worker is spawned on the edge (the command core's hub_spawn routes there)
    w = "s_accbw" <> Integer.to_string(System.unique_integer([:positive]))
    r = Runtime.handle(%{"op" => "spawn", "session" => w, "topic" => t, "role" => "worker", "name" => "w1", "parent" => m,
                         "spawn" => %{"task" => task, "done_when" => "done"}})
    assert is_map(r) and r["error"] == nil, inspect(r)

    # the first tool call is running
    wait(fn -> File.exists?(m0) end, 90_000, "first tool started", diag)
    i0 = Polianka.Session.Server.info(w)
    pid0 = GenServer.whereis(Polianka.Session.Server.via(w))
    refute File.exists?(m1)

    # Lili allows the worker's access request (the route Root.Server takes for an answered card)
    ask = %{"id" => "a_e2e1", "session" => w,
            "access" => %{"op" => "request", "session" => w, "proposed" => %{"write" => [Path.join(c.dir, "granted") <> "/**"]}}}
    send(Process.whereis(Runtime), {:root_handler, :access, ask, %{"option" => "allow", "via" => "web"}})

    # the restart waits for the running tool: it is not cut
    restarted = fn -> (Runtime.sessions()[w] || %{})["access_pending_restart"] == false and has?(c, t, "sandbox.changed", w) end
    Process.sleep(1_000)
    refute restarted.(), "restarted while the first tool was still running"
    wait(restarted, 60_000, "access restart", diag)
    t_restart = System.os_time(:nanosecond)
    assert File.exists?(m1), "the first tool call was cut by the restart"
    t_m1 = m1 |> File.read!() |> String.trim() |> String.to_integer()
    assert t_m1 <= t_restart

    # the restart came at the boundary, not at the turn end: the old daemon never ran the second call
    wait(fn -> live?(w) end, 60_000, "worker live again", diag)
    i1 = Polianka.Session.Server.info(w)
    pid1 = GenServer.whereis(Polianka.Session.Server.via(w))
    # the restart resumes the same jcode session (same jsid) under a new session server
    assert pid1 != pid0 or i1[:swaps] != i0[:swaps] or i1[:run] != i0[:run], "no restart: #{inspect({pid0, pid1, i0, i1}, limit: 30)}"
    assert (Runtime.sessions()[w]["access"] || %{})["write"] |> List.wrap() |> Enum.any?(&String.ends_with?(&1, "granted/**"))
    wait(fn -> File.exists?(c.llm_log) and File.read!(c.llm_log) =~ "access granted" end, 60_000, "grant note reached the worker LLM", diag)
    if File.exists?(m2) do
      t_m2 = m2 |> File.read!() |> String.trim() |> String.to_integer()
      assert t_m2 > t_m1 and t_m2 >= t_restart - 2_000_000_000, "second call ran before the restart"
    end
    Logger.info("access boundary e2e: m1=#{t_m1} restart_seen=#{t_restart} m2=#{File.exists?(m2)}")
  end

  # ------------------------------------------------------------ helpers

  defp live?(id) do
    match?(%{status: s} when s in [:idle, :busy, :waiting_ask], (try do Polianka.Session.Server.info(id) catch _, _ -> nil end))
  end

  defp events(c, t), do: (case Reader.read(c.store, t, 0, 5000) do {:ok, l} -> l; l when is_list(l) -> l; _ -> [] end)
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
