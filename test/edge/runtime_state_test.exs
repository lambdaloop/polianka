defmodule Polianka.Edge.Runtime.StateTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.State

  test "migrate fills every key of a v4 state and drops the dead ones" do
    old = %{vsn: 4, o: [], sessions: %{}, tasks: %{}, mgr_relaunch: %{"t" => %{"n" => 1}}}
    {:ok, st} = Polianka.Edge.Runtime.code_change(4, old, [])
    refute Map.has_key?(st, :tasks)
    assert st.mgr_relaunch == %{"t" => %{"n" => 1}}
    assert st.respec == %{busy: nil, done: %{}, seen: %{}}
    assert st.ghost_swept == nil
    assert Enum.all?(State.keys() -- [:o, :db, :root, :sessions, :mirror, :server], &Map.has_key?(st, &1))
  end

  test "migrate is idempotent" do
    st = State.new(%{o: [], sessions: %{}})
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
