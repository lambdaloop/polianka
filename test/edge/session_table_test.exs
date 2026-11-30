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

  test "B189: a row whose topic changes mid-write is not written by a second lane until the first landed", %{db: db} do
    me = self()

    writer = fn db, pairs ->
      topics = for {"s:" <> _, r} <- pairs, do: r["topic"]

      if topics != [] do
        send(me, {:write, self(), topics})

        receive do
          :go -> :ok
        end
      end

      EdgeStore.kv_put_many(db, pairs)
    end

    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    tab = :"st_test_#{System.unique_integer([:positive])}"
    {:ok, pid} = SessionTable.start_link(table: tab, db: db, writer: writer)
    :ok = SessionTable.put(pid, %{"id" => "s1", "topic" => "A"})
    first = Task.async(fn -> SessionTable.flush(pid) end)
    assert_receive {:write, lane_a, ["A"]}
    :ok = SessionTable.put(pid, %{"id" => "s1", "topic" => "B"})
    second = Task.async(fn -> SessionTable.flush(pid) end)
    refute_receive {:write, _, _}, 200

    send(lane_a, :go)
    assert_receive {:write, lane_b, ["B"]}, 2_000
    send(lane_b, :go)
    assert :ok = Task.await(first, 5_000)
    assert :ok = Task.await(second, 5_000)
    assert {%{"s1" => %{"topic" => "B"}}, false} = SessionTable.load(db)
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

      # a slow read-back must not hold the caller (the table process, inside its flush): sample returns
      # while run waits, or the call blocks and the test fails on its timeout
      # (no wall-clock bound, so load cannot flake it)
      assert :ok = SessionParity.sample(db, tab, ["a"], fn -> 1 end, run)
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

  describe "write lanes" do
    setup %{db: db} do
      me = self()
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      tab = :"st_lane_#{System.unique_integer([:positive])}"

      # a writer that sticks on the rows of topic "slow" until released, and reports every write
      writer = fn _db, pairs ->
        keys = for {k, _} <- pairs, do: k
        slow? = Enum.any?(pairs, fn {_, r} -> is_map(r) and r["topic"] == "slow" end)
        send(me, {:write_start, self(), keys})

        if slow? do
          receive do
            :release -> :ok
          end
        end

        send(me, {:write_done, keys})
        :ok
      end

      {:ok, pid} = SessionTable.start_link(table: tab, db: db, writer: writer)
      {:ok, tab: tab, pid: pid}
    end

    test "a write stuck for one topic delays neither a put nor another topic's write", %{pid: pid} do
      :ok = SessionTable.put(pid, %{"id" => "a", "topic" => "slow"})
      :ok = SessionTable.put(pid, %{"id" => "b", "topic" => "fast"})
      send(pid, :flush)
      assert_receive {:write_start, slow_writer, ["s:a"]}, 1_000

      # the other topic is written while the slow one is stuck
      assert_receive {:write_done, ["s:b"]}, 1_000
      # put returns while the slow topic is held (a blocked put exits on the call timeout), no wall-clock bound
      assert :ok = SessionTable.put(pid, %{"id" => "c", "topic" => "fast"})
      refute_received {:write_done, ["s:a"]}

      send(slow_writer, :release)
      assert_receive {:write_done, ["s:a"]}, 1_000
    end

    test "writes of one topic stay in order and the next one carries the latest row", %{pid: pid, tab: tab} do
      :ok = SessionTable.put(pid, %{"id" => "a", "topic" => "slow", "v" => 1})
      send(pid, :flush)
      assert_receive {:write_start, w1, ["s:a"]}, 1_000
      :ok = SessionTable.put(pid, %{"id" => "a", "topic" => "slow", "v" => 2})
      send(pid, :flush)
      # one write in flight per topic: the second waits for the first
      refute_receive {:write_start, _, ["s:a"]}, 200

      flusher = Task.async(fn -> SessionTable.flush(pid) end)
      send(w1, :release)
      assert_receive {:write_start, w2, ["s:a"]}, 1_000
      assert SessionTable.get(tab, "a")["v"] == 2
      send(w2, :release)
      assert :ok = Task.await(flusher, 5_000)
    end

    test "a failed lane keeps its rows for the retry, other topics are not held", %{db: db, tab: tab} do
      me = self()
      calls = :counters.new(1, [])

      writer = fn db, pairs ->
        keys = for {k, _} <- pairs, do: k

        if keys == ["s:a"] do
          n = :counters.get(calls, 1)
          :counters.add(calls, 1, 1)
          send(me, {:try, n, keys})
          if n == 0, do: {:error, :disk}, else: EdgeStore.kv_put_many(db, pairs)
        else
          EdgeStore.kv_put_many(db, pairs)
        end
      end

      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      tab2 = :"#{tab}_f"
      {:ok, pid} = SessionTable.start_link(table: tab2, db: db, writer: writer)
      :ok = SessionTable.put(pid, %{"id" => "a", "topic" => "t"})
      assert :ok = SessionTable.flush(pid)
      assert_receive {:try, 0, ["s:a"]}
      assert SessionTable.get(tab2, "a")["topic"] == "t"
      # the retry timer writes it again
      assert_receive {:try, 1, ["s:a"]}, 2_000
      assert :ok = SessionTable.flush(pid)
      assert {%{"a" => %{"topic" => "t"}}, false} = SessionTable.load(db)
    end

    test "stopping the table writes what is pending", %{db: db} do
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      tab = :"st_term_#{System.unique_integer([:positive])}"
      {:ok, pid} = SessionTable.start_link(table: tab, db: db)
      :ok = SessionTable.put(pid, %{"id" => "a", "topic" => "t"})
      :ok = GenServer.stop(pid)
      assert {%{"a" => %{"topic" => "t"}}, false} = SessionTable.load(db)
    end
  end

  test "B070: merges from many processes into one row lose none of the updates", %{db: db} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    tab = :"st_test_#{System.unique_integer([:positive])}"
    {:ok, pid} = SessionTable.start_link(table: tab, db: db)
    :ok = SessionTable.put(pid, %{"id" => "s1", "topic" => "t1"})

    1..100
    |> Task.async_stream(fn i -> SessionTable.merge(pid, "s1", %{"k#{i}" => i}) end, max_concurrency: 50)
    |> Stream.run()

    row = SessionTable.get(tab, "s1")
    assert Enum.all?(1..100, &(row["k#{&1}"] == &1))
    assert row["topic"] == "t1"
    assert SessionTable.merge(pid, "missing", %{"a" => 1}) == :missing
    assert SessionTable.get(tab, "missing") == nil
  end
end
