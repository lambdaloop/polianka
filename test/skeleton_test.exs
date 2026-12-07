defmodule Polianka.SkeletonTest do
  use ExUnit.Case, async: false
  @moduletag capture_log: true

  test "library mode starts registry, tasks and the edge sessions only" do
    assert Process.whereis(Polianka.Registry)
    assert Process.whereis(Polianka.Tasks)
    assert Process.whereis(Polianka.Edge.Supervisor)
    assert Process.whereis(Polianka.Sessions)
    refute Process.whereis(Polianka.Core.Supervisor)
  end

  defp start_core do
    Application.put_env(
      :polianka,
      PoliankaWeb.Endpoint,
      Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
        server: false,
        secret_key_base: String.duplicate("k", 64)
      )
    )

    # LiveView test files start a bare endpoint and may leave it running
    # (a supervisor ignores exit signals from non-parents: stop it synchronously)
    if pid = Process.whereis(PoliankaWeb.Endpoint), do: Supervisor.stop(pid)

    # an edge-only app runs its own config loader (Application.config_loader/1); the core tree
    # starts one too, so hand the name over for the test and restore the app-level loader after
    handed_over? =
      Supervisor.terminate_child(Polianka.Supervisor, Polianka.Config.Loader) == :ok

    {:ok, _} = Supervisor.start_child(Polianka.Roles, Polianka.Core.Supervisor)

    on_exit(fn ->
      Supervisor.terminate_child(Polianka.Roles, Polianka.Core.Supervisor)
      Supervisor.delete_child(Polianka.Roles, Polianka.Core.Supervisor)
      if handed_over?, do: Supervisor.restart_child(Polianka.Supervisor, Polianka.Config.Loader)
    end)
  end

  defp kill_and_wait(name) do
    pid = whereis(name)
    ref = Process.monitor(pid)
    # an abnormal stop: the process (a supervisor here) shuts its children down, then exits :crash
    spawn(fn -> catch_exit(GenServer.stop(pid, :crash, 5000)) end)
    assert_receive {:DOWN, ^ref, _, _, _}, 1000

    Enum.find_value(1..50, fn _ ->
      Process.sleep(10)
      (p = whereis(name)) && p != pid && p
    end)
  end

  # Phoenix.PubSub registers its name on an ETS table, so find it as a bus child
  defp whereis(Polianka.PubSub) do
    Enum.find_value(Supervisor.which_children(Polianka.Core.Bus), fn
      {Phoenix.PubSub.Supervisor, p, _, _} when is_pid(p) -> p
      {Polianka.PubSub, p, _, _} when is_pid(p) -> p
      _ -> nil
    end)
  end

  defp whereis(name), do: Process.whereis(name)

  test "core starts under the roles supervisor and health reports it" do
    start_core()
    h = Polianka.Health.report()
    # the store banner also carries the real free space of the test data dir (a nearly full host share
    # raises "Disk low"), which says nothing about whether the core started: only a disk banner is tolerated
    refute h.store.wedged
    assert h.ok or h.store_banner =~ "Disk"
    assert h.proto == Polianka.Protocol.Generated.proto_version()
    assert h.topics == 0
  end

  test "core crashes never touch the edge sessions, and PubSub or Endpoint crashes never restart Topics" do
    start_core()
    sessions = Process.whereis(Polianka.Sessions)
    topics = Process.whereis(Polianka.Topics)
    assert kill_and_wait(Polianka.PubSub)
    assert kill_and_wait(PoliankaWeb.Endpoint)
    assert Process.whereis(Polianka.Topics) == topics
    assert kill_and_wait(Polianka.Topics)
    assert Process.whereis(Polianka.Sessions) == sessions
    # the whole core going down is still contained in Roles
    core = Process.whereis(Polianka.Core.Supervisor)
    Supervisor.terminate_child(Polianka.Roles, Polianka.Core.Supervisor)
    refute Process.alive?(core)
    assert Process.whereis(Polianka.Sessions) == sessions
  end

  test "repeated PubSub crashes restart the bus subtree only, never the core or the store" do
    start_core()
    core = Process.whereis(Polianka.Core.Supervisor)
    store = Process.whereis(Polianka.EventStore)
    topics = Process.whereis(Polianka.Topics)
    for _ <- 1..6, do: assert(kill_and_wait(Polianka.PubSub)) && Process.sleep(30)
    Process.sleep(100)
    assert Process.whereis(Polianka.Core.Supervisor) == core
    assert Process.whereis(Polianka.EventStore) == store
    assert Process.whereis(Polianka.Topics) == topics
    assert Process.whereis(Polianka.Core.Indexes)
  end

  test "an endpoint crash loop exhausts the web supervisor, not the core" do
    start_core()
    core = Process.whereis(Polianka.Core.Supervisor)
    topics = Process.whereis(Polianka.Topics)
    for _ <- 1..4, do: kill_and_wait(PoliankaWeb.Endpoint) || Process.sleep(50)
    Process.sleep(100)
    # web supervisor gave up after 3 in 5 s and was restarted once by the core
    assert Process.whereis(Polianka.Core.Supervisor) == core
    assert Process.whereis(Polianka.Topics) == topics
    assert Process.whereis(PoliankaWeb.Endpoint)
  end

  test "a registry crash restarts what depends on it" do
    edge = Process.whereis(Polianka.Edge.Supervisor)
    assert kill_and_wait(Polianka.Registry)
    Process.sleep(100)
    assert (e2 = Process.whereis(Polianka.Edge.Supervisor)) && e2 != edge
    assert Process.whereis(Polianka.Sessions)
  end

  test "role edge adds the worktree pools and build slots, and core the indexes" do
    cache = Path.join(System.tmp_dir!(), "pe-skel-cache-#{System.unique_integer([:positive])}")
    Application.put_env(:polianka, :cache_dir, cache)

    restart_edge = fn edge ->
      :ok = Supervisor.terminate_child(Polianka.Roles, Polianka.Edge.Supervisor)
      :ok = Supervisor.delete_child(Polianka.Roles, Polianka.Edge.Supervisor)
      {:ok, _} = Supervisor.start_child(Polianka.Roles, {Polianka.Edge.Supervisor, edge: edge})
    end

    on_exit(fn ->
      restart_edge.(false)
      Application.delete_env(:polianka, :cache_dir)
    end)

    restart_edge.(true)
    assert Process.whereis(Polianka.Worktrees)
    assert Process.whereis(Polianka.BuildSlots)
    assert Process.whereis(Polianka.Sessions)
    start_core()
    assert Process.whereis(Polianka.Core.Indexes)
  end

  test "role edge with a runtime config starts the edge runtime before the link, which gets its command handler" do
    Application.put_env(:polianka, :edge_runtime, root: "/tmp/pe-rt-unused")

    Application.put_env(:polianka, :edge_link,
      db: "/tmp/pe-edge-unused.db",
      url: "ws://127.0.0.1:1/ws/edge",
      edge: "e",
      token: "t"
    )

    on_exit(fn ->
      Application.delete_env(:polianka, :edge_runtime)
      Application.delete_env(:polianka, :edge_link)
    end)

    {:ok, {_flags, specs}} = Polianka.Edge.Supervisor.init(edge: true)
    ids = Enum.map(specs, & &1.id)
    rt = Enum.find_index(ids, &(&1 == Polianka.Edge.Runtime))
    link = Enum.find_index(specs, &match?(%{start: {Polianka.EdgeLink.Client, _, _}}, &1))
    assert rt && link && rt < link
    %{start: {_, _, [cfg]}} = Enum.at(specs, link)
    assert is_function(cfg[:command_handler], 1)

    {:ok, {_flags, lib}} = Polianka.Edge.Supervisor.init(edge: false)
    refute Enum.any?(lib, &(&1.id == Polianka.Edge.Runtime))
  end

  test "a core node without role edge starts the machine agent on its store only when machine_agent is on" do
    on_exit(fn -> Application.delete_env(:polianka, :machine_agent) end)
    agent = fn specs -> Enum.find(specs, &(&1.id == Polianka.Machine.Agent)) end

    {:ok, {_flags, off}} = Polianka.Edge.Supervisor.init(edge: false, records_store: Polianka.EventStore)
    refute agent.(off)

    Application.put_env(:polianka, :machine_agent, true)
    {:ok, {_flags, lib}} = Polianka.Edge.Supervisor.init(edge: false)
    refute agent.(lib)

    {:ok, {_flags, core}} = Polianka.Edge.Supervisor.init(edge: false, records_store: Polianka.EventStore)
    assert %{start: {Polianka.Machine.Agent, :start_link, [[store: Polianka.EventStore]]}} = agent.(core)
  end
end
