defmodule Polianka.TopicNode.NoAutostartTest do
  # architecture B3b: a topic node boots its runtime (boot: true) but starts nothing until a holder attaches
  use ExUnit.Case, async: false
  alias Polianka.Edge.{Router, Runtime, TopicEdge}
  alias Polianka.Edge.Runtime.{Lease, Mirror}

  @moduletag :tmp_dir
  @topic "na1"

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    me = self()
    # the node's own runtime.db holds the rows of its one topic: a manager and a worker, both live
    File.mkdir_p!(dir)
    db = Polianka.EdgeStore.open(Path.join(dir, "runtime.db"))

    rows =
      for {id, role} <- [{"mgr", "manager"}, {"w1", "worker"}], into: %{} do
        {id,
         %{
           "id" => id,
           "topic" => @topic,
           "role" => role,
           "name" => role,
           "status" => "live",
           "cwd" => dir,
           "adopted" => false,
           "at" => 0
         }}
      end

    :ok = Polianka.EdgeStore.kv_put(db, "sessions", rows)
    Polianka.EdgeStore.close(db)

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"na_node_#{System.unique_integer([:positive])}"

    opts = [
      name: name,
      root: dir,
      edge: "e1",
      boot: true,
      hosts: false,
      watch_rows: false,
      root_watch_ms: 0,
      boot_opts: [every_ms: 1, batch: 4],
      start: fn o ->
        send(me, {:start, o})
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end,
      root_start: fn o ->
        send(me, {:root_start, o})
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end,
      launch_attempts: 1,
      publish: fn _, _, _ -> :ok end
    ]

    start_supervised!({Runtime, opts}, id: name)
    {:ok, rt: name}
  end

  test "a booted node with no holder starts no root and no session", %{rt: rt} do
    assert Polianka.TestWait.until(fn -> TopicEdge.whereis(rt, @topic) end, 5_000)
    refute_receive {:start, _}, 500
    refute_receive {:root_start, _}, 100
    tab = Mirror.mirror_table(Router.inst(rt))
    refute Lease.attached?(%{mirror: tab, inst: Router.inst(rt), topic: @topic})
  end

  test "the first attach is what starts them", %{rt: rt} do
    assert Polianka.TestWait.until(fn -> TopicEdge.whereis(rt, @topic) end, 5_000)
    refute_receive {:start, _}, 300
    Runtime.handle(rt, %{"op" => "topic_attach", "topic" => @topic, "args" => %{"topic" => @topic, "pid" => "4242"}})
    assert_receive msg when elem(msg, 0) in [:start, :root_start], 5_000
  end
end
