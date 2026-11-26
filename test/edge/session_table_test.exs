defmodule Polianka.Edge.SessionTableTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.SessionTable
  alias Polianka.EdgeStore

  setup do
    dir = Path.join(System.tmp_dir!(), "st_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    db = EdgeStore.open(Path.join(dir, "runtime.db"))
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, db: db}
  end

  test "put is visible in ETS before the reply, flush persists rows and the index", %{db: db} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    tab = :"st_test_#{System.unique_integer([:positive])}"
    {:ok, pid} = SessionTable.start_link(table: tab, db: db)
    r = %{"id" => "s1", "topic" => "t1", "status" => "live"}
    :ok = SessionTable.put(pid, r)
    assert SessionTable.get(tab, "s1") == r
    assert SessionTable.sessions(tab, "t1") == %{"s1" => r}
    assert SessionTable.sessions(tab, "t2") == %{}
    :ok = SessionTable.flush(pid)
    assert SessionTable.load(db) == {%{"s1" => r}, false}
  end

  test "a second table loads the persisted rows; the legacy blob is rewritten as rows", %{db: db} do
    EdgeStore.kv_put_many(db, [{"sessions", %{"a" => %{"id" => "a", "topic" => "t"}}}])
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    tab = :"st_test_#{System.unique_integer([:positive])}"
    {:ok, pid} = SessionTable.start_link(table: tab, db: db)
    assert SessionTable.get(tab, "a")["topic"] == "t"
    :ok = SessionTable.flush(pid)
    assert {%{"a" => _}, false} = SessionTable.load(db)
  end

  test "readers of a table that is gone get nil, not a crash" do
    assert SessionTable.get(:no_such_table_x, "s") == nil
    assert SessionTable.all(:no_such_table_x) == %{}
    assert SessionTable.table_of(:no_such_runtime_x) == nil
  end
end
