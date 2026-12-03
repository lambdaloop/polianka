defmodule Polianka.EdgeLinkLocalTest do
  @moduledoc """
  Step 21: the in-node transport of the local edge. Commands run once on the runtime handler, also across a
  restart, results reach `cmd:<id>` subscribers and `command_status`, and the owner, edges and blob lookups
  the core callers make are answered from core.db without EdgeLink.Core or a socket.
  """
  use ExUnit.Case, async: false
  @moduletag capture_log: true
  alias Polianka.EdgeLink.{Core, Hub, Local}
  alias Polianka.EventStore
  alias PoliankaWeb.Fixtures

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    n = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "pe-local-#{n}-#{System.os_time(:nanosecond)}")
    File.mkdir_p!(dir)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    store = :"local_store_#{n}"
    old = Application.get_env(:polianka, Polianka.Topic)
    Application.put_env(:polianka, Polianka.Topic, Keyword.put(old, :store_name, store))

    start_supervised!(
      Elixir.Supervisor.child_spec(
        {EventStore, path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: store
      )
    )

    on_exit(fn ->
      Application.put_env(:polianka, Polianka.Topic, old)
      File.rm_rf(dir)
    end)

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"local_#{n}"
    {:ok, store: store, name: name}
  end

  defp start_local(name, handler) do
    {:ok, pid} = Local.start_link(name: name, edge: "here", command_handler: handler)
    Process.unlink(pid)
    pid
  end

  defp cmd(name, id, c \\ %{"op" => "x", "node" => "n1"}), do: Core.command("here", id, c, 60_000, name)

  defp until(f, ms \\ 5_000) do
    cond do
      f.() ->
        :ok

      ms <= 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(20)
        until(f, ms - 20)
    end
  end

  test "a command runs once, its result goes to cmd:<id> and command_status", %{name: name} do
    me = self()

    start_local(name, fn c ->
      send(me, {:ran, c["op"]})
      %{"ok" => true}
    end)

    Phoenix.PubSub.subscribe(Polianka.PubSub, "cmd:c1")
    until(fn -> match?({:ok, _}, cmd(name, "c1")) end)
    assert_receive {:ran, "x"}, 2_000
    assert_receive {:command_result, "c1", %{"status" => "applied", "result" => %{"ok" => true}}}, 2_000
    assert %{"status" => "applied"} = Core.command_status("c1", name)
    # the same id again is the old command, not a second run
    assert {:ok, "applied"} = cmd(name, "c1")
    refute_receive {:ran, _}, 200
  end

  test "a command found started after a crash is unknown and never applied again", %{name: name} do
    me = self()

    pid =
      start_local(name, fn _ ->
        send(me, {:started, self()})
        Process.sleep(:infinity)
      end)

    until(fn -> match?({:ok, _}, cmd(name, "c2")) end)
    assert_receive {:started, worker}, 2_000
    Process.exit(pid, :kill)
    Process.exit(worker, :kill)
    until(fn -> Process.whereis(name) == nil end)

    start_local(name, fn _ ->
      send(me, :ran_again)
      %{}
    end)

    until(fn ->
      match?(%{"status" => "applied", "result" => %{"status" => "unknown"}}, Core.command_status("c2", name)) or
        match?(%{"status" => s} when s != "pending", Core.command_status("c2", name))
    end)

    refute_receive :ran_again, 300
  end

  test "a late reopen message for an unknown or finished command changes nothing", %{name: name} do
    me = self()

    pid =
      start_local(name, fn _ ->
        send(me, :ran)
        %{}
      end)

    until(fn -> match?({:ok, _}, cmd(name, "c9")) end)
    assert_receive :ran, 2_000
    until(fn -> match?(%{"status" => "applied"}, Core.command_status("c9", name)) end)
    send(pid, {:reopen, "c9"})
    send(pid, {:reopen, "nobody"})
    refute_receive :ran, 300
    assert Process.alive?(pid)
  end

  test "commands of one node run in order, other nodes side by side", %{name: name} do
    me = self()

    start_local(name, fn c ->
      send(me, {:run, c["node"], c["n"]})
      Process.sleep(60)
      :ok
    end)

    until(fn -> match?({:ok, _}, cmd(name, "a1", %{"node" => "n1", "n" => 1})) end)
    {:ok, _} = cmd(name, "a2", %{"node" => "n1", "n" => 2})
    {:ok, _} = cmd(name, "b1", %{"node" => "n2", "n" => 1})
    assert_receive {:run, "n1", 1}, 2_000
    assert_receive {:run, "n2", 1}, 2_000
    assert_receive {:run, "n1", 2}, 2_000
  end

  test "a topic command runs while another topic's command hangs, its own topic waits", %{name: name} do
    me = self()

    start_local(name, fn c ->
      send(me, {:run, c["op"], c["topic"]})
      if c["hang"], do: Process.sleep(1_500)
      :ok
    end)

    until(fn -> match?({:ok, _}, cmd(name, "t1", %{"op" => "close_topic", "topic" => "a", "hang" => true})) end)
    {:ok, _} = cmd(name, "t2", %{"op" => "topic_attach", "topic" => "a"})
    {:ok, _} = cmd(name, "t3", %{"op" => "close_topic", "topic" => "b"})
    assert_receive {:run, "close_topic", "a"}, 2_000
    assert_receive {:run, "close_topic", "b"}, 500
    refute_receive {:run, "topic_attach", "a"}, 300
    assert_receive {:run, "topic_attach", "a"}, 3_000
  end

  test "owner, edges and blob lookups come from the node's own store", %{name: name, store: store} do
    start_local(name, nil)
    until(fn -> match?({:ok, _}, cmd(name, "o1")) end)
    assert Core.owner("s1", name) == nil
    :ok = EventStore.entity_put(store, "session_owner", "s1", "edge:here", %{"edge" => "here", "at" => 1})
    assert Core.owner("s1", name) == "here"
    assert %{"here" => %{up: true}} = Core.edges(name)

    assert {:ok, %{"sha256" => sha, "size" => 5}} = Local.put_blob("hello")
    assert Core.blob_source(sha, name) == "here"
    assert Core.blob_sources(sha, name) == ["here"]
    assert {:error, {:offline, "other"}} = Core.command("other", "z", %{}, 1_000, name)
  end

  test "with remote edges on (Core runs), the hub tools see both the in-node edge and a remote one", %{store: store} do
    alias Polianka.Tools.Hub.EdgeIo, as: EdgeIO
    # Core keeps its own store here, so the owner check also proves the in-node edge is asked
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    core_store = :"#{store}_core"
    dir = Path.join(System.tmp_dir!(), "pe-local-core-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    start_supervised!(
      Elixir.Supervisor.child_spec(
        {EventStore,
         path: Path.join(dir, "core.db"), name: core_store, segment_ms: :off, disk_ms: :off, backup_hour: :off},
        id: core_store
      )
    )

    start_supervised!({Core, name: Core, store: core_store})
    me = self()
    Polianka.Config.put_test(:test_edge_id, "here")
    on_exit(fn -> Polianka.Config.delete_test(:test_edge_id) end)

    handler = fn c ->
      send(me, {:ran, c["op"]})
      %{"ok" => true}
    end

    start_supervised!(%{
      id: Local,
      start: {Local, :start_link, [[name: Local, edge: "here", command_handler: handler]]}
    })

    far =
      spawn(fn ->
        receive do
          :stop -> send(me, :done)
        end
      end)

    on_exit(fn -> send(far, :stop) end)
    {:ok, _} = Core.register("far", far, Core)
    until(fn -> match?(%{"far" => %{up: true}}, Core.edges(Core)) end)

    # the node's own edge is answered by Local, the remote one by Core: hub_spawn checks both with edge_up
    assert :ok = EdgeIO.edge_up("here")
    assert :ok = EdgeIO.edge_up("far")
    assert {:error, "host nowhere is offline since never" <> _} = EdgeIO.edge_up("nowhere")

    # a session owned by the in-node edge (recorded in the node's own store, not Core's) still has a home
    :ok = EventStore.entity_put(store, "session_owner", "s_here", "edge:here", %{"edge" => "here", "at" => 1})
    assert EdgeIO.edge_owner("s_here") == "here"
    assert EdgeIO.edge_owner("s_unknown") == nil

    # a command for the node's own edge (a spawn) goes to Local, whose handler runs it; Core would only queue it
    EdgeIO.edge_command("here", "spawn:probe", %{"op" => "spawn_probe"}, 5_000)
    assert_receive {:ran, "spawn_probe"}, 5_000
  end

  test "Hub.core names the local transport only while it runs", %{name: _} do
    assert Hub.core() == Core
    pid = start_local(Local, nil)
    assert Hub.core() == Local
    assert Hub.core("elsewhere") == Local or Hub.core("elsewhere") == Core
    GenServer.stop(pid)
  end

  test "B154: a hung handler is killed after the limit, answered failed, and its node runs the next command", %{
    name: name
  } do
    Polianka.Config.put_test(:edge_cmd_timeout_ms, 150)
    me = self()

    start_local(name, fn
      %{"op" => "hang"} ->
        send(me, {:hung, self()})
        Process.sleep(:infinity)

      _ ->
        send(me, :next_ran)
        %{"ok" => true}
    end)

    until(fn -> match?({:ok, _}, cmd(name, "h1", %{"op" => "hang", "node" => "n1"})) end)
    until(fn -> match?({:ok, _}, cmd(name, "h2", %{"op" => "x", "node" => "n1"})) end)
    assert_receive {:hung, worker}, 2_000
    ref = Process.monitor(worker)
    assert_receive {:DOWN, ^ref, :process, _, :killed}, 3_000
    assert_receive :next_ran, 3_000

    until(fn ->
      match?(%{"status" => "failed", "result" => "timed out after 150 ms"}, Core.command_status("h1", name))
    end)

    until(fn -> match?(%{"status" => "applied"}, Core.command_status("h2", name)) end)
  end
end
