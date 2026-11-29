defmodule Polianka.Edge.RouterCastTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.{Router, Runtime, TopicEdge}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"rc_node_#{System.unique_integer([:positive])}"
    opts = [name: name, root: dir, edge: "e1", boot: false, hosts: false, watch_rows: false, root_watch_ms: 0]
    start_supervised!({Runtime, opts}, id: name)
    {:ok, rt: name}
  end

  test "a cast to a session id with no row starts no edge", %{rt: rt} do
    inst = Router.inst(rt)

    assert :ok =
             Router.cast(rt, {:sid, "ghost-#{System.unique_integer([:positive])}"}, {:harness_cursor, "ghost", 1, nil})

    assert Router.edges(inst) == []
    assert Router.whereis(inst, "") == nil
  end

  test "a cast to a topic still starts its edge", %{rt: rt} do
    t = "rc-#{System.unique_integer([:positive])}"
    assert :ok = Router.cast(rt, {:topic, t}, {:noop, t})
    assert TopicEdge.whereis(rt, t) != nil
  end

  test "B187: a spawn naming no topic and no parent routes to the topic its row will carry", %{rt: rt} do
    inst = Router.inst(rt)

    assert Router.topic_for(inst, %{"op" => "spawn", "session" => "own-1"}) == "own-1"
    assert Router.topic_for(inst, %{"op" => "spawn", "session" => "own-2", "topic" => "tt"}) == "tt"
    # other commands without a topic still route to the empty edge
    assert Router.topic_for(inst, %{"op" => "send"}) == ""
  end
end
