defmodule Polianka.Edge.TopicEdge.StateTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.TopicEdge.State

  test "migrate fills every key of a v4 state and drops the dead ones" do
    old = %{vsn: 4, o: [], db: nil, tasks: %{}, mgr_relaunch: %{"t" => %{"n" => 1}}}
    st = State.migrate(old)
    assert %State{vsn: 4} = st
    refute Map.has_key?(st, :tasks)
    assert st.mgr_relaunch == %{"t" => %{"n" => 1}}
    assert st.respec == %{busy: nil, done: %{}, seen: %{}}
    assert st.ghost_swept == nil
    assert Enum.all?(State.keys() -- [:o, :db, :root, :mirror, :server, :stab, :stab_pid], &Map.has_key?(st, &1))
  end

  test "migrate turns a v2 keys-map and an older struct into the current struct" do
    assert %State{vsn: 4, topic: "t", o: []} = State.migrate(%{vsn: 2, o: [], topic: "t", tasks: %{}})
    assert %State{vsn: 4, topic: "t"} = State.migrate(%State{vsn: 2, o: [], topic: "t"})
  end

  test "the old single-process Runtime state (vsn 7) maps onto the node's processes" do
    old = %{
      vsn: 7,
      o: [],
      db: nil,
      tasks: %{},
      sessions: %{"s1" => %{"id" => "s1", "topic" => "t1"}},
      autonomy: %{"topics" => %{"t1" => "auto"}},
      roots: %{"t1" => self()},
      hosts: %{"t2" => self()},
      mgr_relaunch: %{"t1" => %{"n" => 1}},
      topic_settings: %{"t2" => %{"x" => 1}}
    }

    m = Polianka.Edge.Node.migrate_old_state(old)
    assert m.rows == %{"s1" => %{"id" => "s1", "topic" => "t1"}}
    assert m.autonomy == %{"topics" => %{"t1" => "auto"}}
    assert m.topics["t1"] == %{roots: self(), mgr_relaunch: %{"n" => 1}}
    assert m.topics["t2"] == %{hosts: self(), topic_settings: %{"x" => 1}}
  end

  test "migrate is idempotent" do
    st = State.new(%{o: []})
    assert State.migrate(st) == st
  end

  test "edge db refuses a layout from the future" do
    dir = Path.join(System.tmp_dir!(), "edb-#{System.unique_integer([:positive])}")
    path = Path.join(dir, "x.db")
    db = Polianka.EdgeStore.open(path)
    Polianka.EventStore.Sql.exec!(db, "PRAGMA user_version = 99")
    Polianka.EdgeStore.close(db)
    assert_raise RuntimeError, ~r/schema version 99/, fn -> Polianka.EdgeStore.open(path) end
    File.rm_rf!(dir)
  end
end
