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

  describe "parity of the table with runtime.db" do
    alias Polianka.Edge.SessionParity

    setup %{db: db} do
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      tab = :"st_test_#{System.unique_integer([:positive])}"
      {:ok, pid} = SessionTable.start_link(table: tab, db: db)
      {:ok, tab: tab, pid: pid}
    end

    test "rows written through the table agree with the disk after a flush", %{db: db, tab: tab, pid: pid} do
      :ok = SessionTable.put(pid, %{"id" => "a", "topic" => "t"})
      :ok = SessionTable.put(pid, %{"id" => "b", "topic" => "t"})

      assert %{rows: 2, diffs: [], missing: [], extra: []} = SessionParity.report(:session_table, pid, tab, db)
    end

    test "a row written behind the table's back is reported as a diff, an extra and a missing row", %{
      db: db,
      tab: tab,
      pid: pid
    } do
      :ok = SessionTable.put(pid, %{"id" => "a", "topic" => "t", "status" => "live"})
      :ok = SessionTable.put(pid, %{"id" => "b", "topic" => "t"})
      :ok = SessionTable.flush(pid)
      # another writer: a changed row on disk, and a row only on disk
      EdgeStore.kv_put_many(db, [{"s:a", %{"id" => "a", "topic" => "t", "status" => "gone"}}])
      # a table row that never reaches the disk
      :ets.insert(tab, {"c", %{"id" => "c"}})
      :ets.delete(tab, "b")

      rep = SessionParity.compare(SessionTable.all(tab), elem(SessionTable.load(db), 0))
      assert rep.diffs == ["a"]
      assert rep.missing == ["b"]
      assert rep.extra == ["c"]
    end

    test "check counts a flushed row that does not read back equal", %{db: db, tab: tab, pid: pid} do
      :ok = SessionTable.put(pid, %{"id" => "a"})
      :ok = SessionTable.flush(pid)
      assert SessionParity.check(db, tab, ["a"]) == []
      :ets.insert(tab, {"a", %{"id" => "a", "x" => 1}})
      assert SessionParity.check(db, tab, ["a"]) == ["a"]
      assert SessionParity.sample(db, tab, ["a"], fn -> 2 end) == :ok
    end

    # step 31 item 5
    test "a row that does not survive JSON as is (atoms) is not a false mismatch", %{db: db, tab: tab, pid: pid} do
      :ok = SessionTable.put(pid, %{:kind => "x", "id" => "a", "status" => :live, "n" => [:a, 1]})
      :ok = SessionTable.flush(pid)
      assert SessionParity.check(db, tab, ["a"]) == []
      assert %{diffs: []} = SessionParity.report(:session_table, pid, tab, db)
    end

    test "sample runs the read-back off the caller and compares what the flush wrote, not a later table row", %{
      db: db,
      tab: tab,
      pid: pid
    } do
      me = self()
      :ok = SessionTable.put(pid, %{"id" => "a", "v" => 1})
      :ok = SessionTable.flush(pid)

      run = fn db2, snap ->
        send(me, {:running, self(), snap})

        receive do
          :go -> send(me, {:checked, SessionParity.check_rows(db2, snap)})
        end
      end

      # a slow read-back must not hold the caller (the table process, inside its flush)
      {us, :ok} = :timer.tc(fn -> SessionParity.sample(db, tab, ["a"], fn -> 1 end, run) end)
      assert us < 200_000
      assert_receive {:running, task, %{"a" => %{"v" => 1}}}
      # the table moves on before the read-back runs: not a mismatch of the flushed row
      :ok = SessionTable.put(pid, %{"id" => "a", "v" => 2})
      send(task, :go)
      assert_receive {:checked, []}
    end

    test "a read-back that raises is neither fatal nor a mismatch", %{tab: tab} do
      assert SessionParity.check(:not_a_db, tab, ["a"]) == []
      assert :ok = SessionParity.sample(:not_a_db, tab, ["a"], fn -> 1 end)
    end
  end
end
