defmodule Polianka.EdgeLinkDurablePublishTest do
  @moduledoc "Audit R8: non-delta publish is durable before it returns; edge.db IO errors never crash the client."
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Polianka.EdgeStore
  alias Polianka.EdgeLink.Client
  alias Polianka.EdgeLink.Client.Outbox
  alias Exqlite.Sqlite3

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-ldp-#{System.unique_integer([:positive])}-#{System.pid()}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  # offline client: nothing listens on port 1
  defp client(dir) do
    {:ok, pid} =
      Client.start_link(
        name: nil,
        url: "ws://127.0.0.1:1/ws/edge",
        token: "t",
        edge: "e",
        db: Path.join(dir, "edge.db"),
        ping_ms: 50,
        backoff_ms: 60_000,
        backoff_max_ms: 60_000
      )

    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    pid
  end

  defp until(f, ms \\ 10_000) do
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

  defp kill_and_wait(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
  end

  test "a returned non-delta publish survives an immediate brutal kill", %{dir: dir} do
    pid = client(dir)
    ids = for n <- 1..20, do: elem(Client.publish(pid, "s", "t", %{"type" => "text_done", "payload" => %{"n" => n}}), 1)
    kill_and_wait(pid)
    db = EdgeStore.open(Path.join(dir, "edge.db"))
    assert EdgeStore.count(db) == 20
    assert Enum.map(EdgeStore.page(db, 0, 100), & &1["ev"]["id"]) == ids
    EdgeStore.close(db)
  end

  test "edge.db write errors return an error, keep the event in order and recover", %{dir: dir} do
    pid = client(dir)
    assert {:ok, a} = Client.publish(pid, "s", "t", %{"type" => "x", "payload" => %{}})
    db = :sys.get_state(pid).db
    :ok = Sqlite3.execute(db, "PRAGMA query_only=ON")

    log =
      capture_log(fn ->
        assert {:error, {:store, _}} = Client.publish_durable(pid, "s", "t", %{"type" => "x", "id" => "b"})
        # the compat publish/4 never fails its caller's {:ok, _} match
        assert {:ok, "c"} = Client.publish(pid, "s", "t", %{"type" => "x", "id" => "c"})
        assert Process.alive?(pid)
        assert Client.status(pid).banner =~ "Edge store write failing (2 events"
      end)

    assert log =~ "edge.db write failed"
    :ok = Sqlite3.execute(db, "PRAGMA query_only=OFF")
    # the heartbeat retries the held events
    until(fn -> Client.status(pid).outbox == 3 end)
    assert Client.status(pid).banner =~ "offline"
    # what is on disk, read through the (still referenced) handle after the client is gone
    kill_and_wait(pid)
    assert Enum.map(EdgeStore.page(db, 0, 10), & &1["ev"]["id"]) == [a, "b", "c"]
    EdgeStore.close(db)
  end

  test "store functions return errors instead of raising on a read-only handle", %{dir: dir} do
    db = EdgeStore.open(Path.join(dir, "edge.db"))
    _ = EdgeStore.put(db, "s", "t", "i1", %{})
    :ok = Sqlite3.execute(db, "PRAGMA query_only=ON")
    assert {:error, _} = EdgeStore.put(db, "s", "t", "i2", %{})
    assert {:error, _} = EdgeStore.ack(db, 1)
    assert {:error, _} = EdgeStore.unack(db, 0, 1)
    assert {:error, _} = EdgeStore.prune(db, System.os_time(:millisecond) + 1)
    assert {:error, _} = EdgeStore.kv_put(db, "k", 1)
    assert {:error, _} = EdgeStore.tool_put(db, %{"req_id" => "r"})
    :ok = Sqlite3.execute(db, "PRAGMA query_only=OFF")
    # the failed transactions were rolled back: the handle still works
    assert :ok = EdgeStore.ack(db, 1)
    assert EdgeStore.count(db) == 0
    EdgeStore.close(db)
  end

  test "put_many is one all-or-nothing transaction", %{dir: dir} do
    db = EdgeStore.open(Path.join(dir, "edge.db"))
    rows = for n <- 1..5, do: {"s", "t", %{"id" => "i#{n}"}, false}
    assert [1, 2, 3, 4, 5] = EdgeStore.put_many(db, rows)
    :ok = Sqlite3.execute(db, "PRAGMA query_only=ON")
    assert {:error, _} = EdgeStore.put_many(db, rows)
    :ok = Sqlite3.execute(db, "PRAGMA query_only=OFF")
    assert EdgeStore.count(db) == 5
    EdgeStore.close(db)
  end

  test "concurrent durable publishes share commits, every caller is answered once its event is on disk", %{dir: dir} do
    pid = client(dir)

    tasks =
      for n <- 1..50,
          do: Task.async(fn -> Client.publish(pid, "s#{rem(n, 5)}", "t", %{"type" => "x", "id" => "e#{n}"}) end)

    assert Enum.all?(Task.await_many(tasks, 10_000), &match?({:ok, _}, &1))
    kill_and_wait(pid)
    db = EdgeStore.open(Path.join(dir, "edge.db"))
    assert EdgeStore.count(db) == 50
    assert length(Enum.uniq(Enum.map(EdgeStore.page(db, 0, 100), & &1["ev"]["id"]))) == 50
    EdgeStore.close(db)
  end

  test "an event published without a topic does not block later events (vanishing agent messages)", %{dir: dir} do
    pid = client(dir)
    # a hub-wide event (watch.guard) has no node and no topic: the NOT NULL outbox column used to
    # reject it, and the group commit then failed for every later event of every session
    assert {:ok, g} = Client.publish(pid, "", nil, %{"type" => "watch.guard", "payload" => %{}})
    assert {:ok, a} = Client.publish(pid, "s1", "t", %{"type" => "text_done", "payload" => %{}})
    assert :ok = Client.flush(pid)
    assert Client.status(pid).banner =~ "offline"
    kill_and_wait(pid)
    db = EdgeStore.open(Path.join(dir, "edge.db"))
    assert Enum.map(EdgeStore.page(db, 0, 10), &{&1["ev"]["id"], &1["topic"]}) == [{g, "_hub"}, {a, "t"}]
    EdgeStore.close(db)
  end

  test "rows already held in memory drain: a nil topic is fixed and an unstorable row is dropped", %{dir: dir} do
    pid = client(dir)
    bad = {"s", nil, %{"id" => "poison", "type" => "x"}, false}
    never = {"s", "t", %{"type" => "no id"}, false}

    :sys.replace_state(pid, fn st ->
      %{st | unstored: [bad, never], store_err: "NOT NULL constraint failed: outbox.topic"}
    end)

    log =
      capture_log(fn ->
        assert {:ok, "after"} = Client.publish(pid, "s", "t", %{"type" => "x", "id" => "after"})
        # The drop runs in a :drain_unstored message queued behind the reply; a status call
        # is answered only after it. The log event reaches the capture from the Logger's own
        # process, so wait for the Logger to handle it before the capture ends.
        _ = Client.status(pid)
        Logger.flush()
      end)

    assert log =~ "dropped unstorable event"
    assert Client.status(pid).banner =~ "offline"
    kill_and_wait(pid)
    db = EdgeStore.open(Path.join(dir, "edge.db"))
    assert Enum.map(EdgeStore.page(db, 0, 10), & &1["ev"]["id"]) == ["poison", "after"]
    EdgeStore.close(db)
  end

  test "B088: only a waiter whose own event is still unstored is told the store failed" do
    st = %{unstored: [{"s", "t", %{"id" => "bad"}, false}, {"s", "t", %{"type" => "no id"}, false}]}
    assert Outbox.held?(st, "bad")
    refute Outbox.held?(st, "good")
  end

  test "B155: a row held on a transient error keeps later rows behind it" do
    rows = for n <- 1..4, do: {"s", "t", %{"id" => "e#{n}", "type" => "x"}, false}

    put = fn
      {_, _, %{"id" => "e2"}, _} -> {:error, "disk I/O error"}
      {_, _, %{"id" => id}, _} -> [String.to_integer(String.trim_leading(id, "e"))]
    end

    assert {[1], held} = Outbox.write_each(rows, put)
    assert Enum.map(held, fn {_, _, ev, _} -> ev["id"] end) == ["e2", "e3", "e4"]
  end
end
