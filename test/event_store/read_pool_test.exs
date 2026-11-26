defmodule Polianka.EventStore.ReadPoolTest do
  use ExUnit.Case, async: false
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, ReadPool}

  @moduletag :tmp_dir

  defp start(dir, opts \\ []) do
    base = [
      path: Path.join(dir, "core.db"),
      name: nil,
      segment_ms: nil,
      disk_ms: nil,
      backup_hour: nil,
      lock_wait: 2_000
    ]

    {:ok, pid} = EventStore.start_link(Keyword.merge(base, opts))
    {:ok, _} = EventStore.append(pid, "t", [ev(0)])
    pid
  end

  defp ev(i),
    do: %{
      "id" => "e_rp#{i}_#{System.unique_integer([:positive])}",
      "type" => "post.created",
      "payload" => %{"i" => i, "pad" => String.duplicate("x", 200)}
    }

  defp pool(s), do: :persistent_term.get({EventStore, s, :pool})
  defp p(xs, q), do: Enum.at(Enum.sort(xs), min(length(xs) - 1, trunc(length(xs) * q)))

  test "reads run on the pool, see committed data, and reject writes", %{tmp_dir: dir} do
    s = start(dir)
    assert %{size: 4, free: 4} = ReadPool.status(pool(s))
    {:ok, _} = EventStore.append(s, "t", [ev(1), ev(2)])
    assert {:ok, [[3]]} = Reader.q(s, "SELECT count(*) FROM events", [], 2_000)
    assert {:error, msg} = Reader.q(s, "DELETE FROM events", [], 2_000)
    assert msg =~ "readonly"
    assert {:ok, [[3]]} = Reader.q(s, "SELECT count(*) FROM events", [], 2_000)
  end

  test "a suspended writer does not block reads", %{tmp_dir: dir} do
    s = start(dir)
    :ok = :sys.suspend(s)
    {us, r} = :timer.tc(fn -> Reader.q(s, "SELECT count(*) FROM events", [], 2_000) end)
    :ok = :sys.resume(s)
    assert r == {:ok, [[1]]}
    assert us < 500_000
  end

  defp storm(s, n) do
    for i <- 1..2_000 |> Enum.chunk_every(200), do: {:ok, _} = EventStore.append(s, "t", Enum.map(i, &ev/1))
    heavy = "SELECT count(*), sum(length(a.payload)) FROM events a JOIN events b ON b.rowid % 200 = a.rowid % 200"
    stop = :atomics.new(1, [])

    readers =
      for _ <- 1..16 do
        Task.async(fn ->
          Stream.repeatedly(fn -> Reader.q(s, heavy, [], 5_000) end)
          |> Enum.take_while(fn r -> :atomics.get(stop, 1) == 0 and match?({:ok, _}, r) end)
          |> length()
        end)
      end

    Process.sleep(100)

    lat =
      for i <- 1..n do
        {us, {:ok, _}} = :timer.tc(fn -> EventStore.append(s, "t", [ev(10_000 + i)]) end)
        us
      end

    :atomics.put(stop, 1, 1)
    reads = readers |> Enum.map(&Task.await(&1, 60_000)) |> Enum.sum()
    {reads, lat}
  end

  @tag timeout: 180_000
  test "appends stay fast under a read storm (p99)", %{tmp_dir: dir} do
    s = start(dir)
    {reads, lat} = storm(s, 100)
    p99 = p(lat, 0.99) / 1000

    IO.puts(
      "read storm (pool of 4): #{reads} heavy reads, append p50 #{p(lat, 0.5) / 1000} ms, p99 #{p99} ms, max #{Enum.max(lat) / 1000} ms"
    )

    # how many heavy reads fit in the append window depends on machine load; just require a real storm
    assert reads >= 1
    # a read on the writer blocked appends for about 2 s here (measured p50 2231 ms); the pool keeps p99 near 4 ms.
    # 1 s leaves room for a loaded host and still fails a writer-blocked append path
    assert p99 < 1_000
    assert {:ok, [[2101]]} = Reader.q(s, "SELECT count(*) FROM events", [], 2_000)
    GenServer.stop(s)
  end

  test "a slow read is interrupted at its deadline, on its own connection", %{tmp_dir: dir} do
    s = start(dir)

    slow =
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 100000000000) SELECT count(*) FROM c"

    {us, r} = :timer.tc(fn -> Reader.q(s, slow, [], 300) end)
    assert r == {:error, :timeout}
    assert us < 1_000_000
    assert {:ok, [[1]]} = Reader.q(s, "SELECT count(*) FROM events", [], 2_000)
  end

  test "the queue is bounded and expired requests are dropped", %{tmp_dir: dir} do
    s = start(dir, read_pool: 1)

    slow =
      "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 100000000000) SELECT count(*) FROM c"

    t = Task.async(fn -> Reader.q(s, slow, [], 500) end)
    Process.sleep(50)
    # queued behind the slow read, gives up first
    assert {:error, :timeout} = Reader.q(s, "SELECT 1", [], 100)
    assert {:error, :timeout} = Task.await(t)
    assert {:ok, [[1]]} = Reader.q(s, "SELECT 1", [], 1_000)
  end

  test "a crashed reader connection doesn't affect the writer", %{tmp_dir: dir} do
    s = start(dir)
    pl = pool(s)
    [w | _] = ReadPool.workers(pl)
    Process.exit(w, :kill)
    {:ok, [2]} = EventStore.append(s, "t", [ev(1)])
    Polianka.TestWait.until(fn -> match?(%{size: 4, free: 4, restarts: 1}, ReadPool.status(pl)) end)
    assert %{size: 4, free: 4, restarts: 1} = ReadPool.status(pl)
    for _ <- 1..20, do: assert({:ok, [[2]]} = Reader.q(s, "SELECT count(*) FROM events", [], 2_000))
    assert Process.alive?(s)
    {:ok, [3]} = EventStore.append(s, "t", [ev(2)])
  end

  test "a crashed pool is restarted by the writer", %{tmp_dir: dir} do
    s = start(dir)
    old = pool(s)
    Process.exit(old, :kill)
    Process.sleep(100)
    assert pool(s) != old and is_pid(pool(s))
    assert {:ok, [[1]]} = Reader.q(s, "SELECT count(*) FROM events", [], 2_000)
    {:ok, [2]} = EventStore.append(s, "t", [ev(1)])
  end

  test "the pool dies with the writer and the store reopens", %{tmp_dir: dir} do
    s = start(dir)
    pl = pool(s)
    ws = ReadPool.workers(pl)
    GenServer.stop(s)
    refute Process.alive?(pl)
    refute Enum.any?(ws, &Process.alive?/1)
    s2 = start(dir)
    assert {:ok, [[2]]} = Reader.q(s2, "SELECT count(*) FROM events", [], 2_000)
  end

  test "read_pool: 0 falls back to reads on the writer", %{tmp_dir: dir} do
    s = start(dir, read_pool: 0)
    assert :persistent_term.get({EventStore, s, :pool}, nil) == nil
    assert {:ok, [[1]]} = Reader.q(s, "SELECT count(*) FROM events", [], 2_000)
  end

  @tag :python
  test "another OS process still can't open the file", %{tmp_dir: dir} do
    case System.find_executable("python3") do
      nil ->
        :ok

      py ->
        _s = start(dir)
        path = Path.join(dir, "core.db")

        code =
          "import sqlite3,sys\ntry:\n  c=sqlite3.connect(sys.argv[1],timeout=0.2); c.execute('select count(*) from events').fetchall(); print('opened')\nexcept Exception as e: print('err', e)\n"

        {out, 0} = System.cmd(py, ["-c", code, path])
        assert out =~ "locked"
        refute File.exists?(path <> "-shm")
    end
  end

  # ------------------------------------------------------------------ snapshot

  test "snapshot: consistent verified copy while appends continue", %{tmp_dir: dir} do
    s = start(dir)
    for c <- Enum.chunk_every(1..5_000, 500), do: {:ok, _} = EventStore.append(s, "t", Enum.map(c, &ev/1))
    stop = :atomics.new(1, [])

    writer =
      Task.async(fn ->
        Stream.iterate(0, &(&1 + 1))
        |> Enum.take_while(fn i ->
          {us, {:ok, _}} = :timer.tc(fn -> EventStore.append(s, "t", [ev(100_000 + i)]) end)
          send(self(), {:lat, us})
          :atomics.get(stop, 1) == 0
        end)
        |> then(fn xs -> {length(xs), for(_ <- xs, do: receive(do: ({:lat, us} -> us)))} end)
      end)

    Process.sleep(50)
    dest = Path.join([dir, "snaps", "core-snap.db"])
    assert {:ok, info} = EventStore.snapshot(s, dest, 60_000)
    :atomics.put(stop, 1, 1)
    {n, lat} = Task.await(writer, 30_000)

    IO.puts(
      "snapshot: #{info.bytes} bytes, #{info.events} events in #{info.ms} ms; #{n} appends meanwhile, max #{Enum.max(lat) / 1000} ms"
    )

    assert info.events >= 5_001
    assert info.path == dest
    assert Enum.max(lat) < 250_000
    {:ok, db} = Exqlite.Sqlite3.open(dest, mode: :readonly)
    assert {:ok, "ok"} = Polianka.EventStore.Sql.one(db, "PRAGMA integrity_check")
    assert {:ok, n2} = Polianka.EventStore.Sql.one(db, "SELECT count(*) FROM events")
    Exqlite.Sqlite3.close(db)
    assert n2 == info.events
    assert {:error, {:exists, _}} = EventStore.snapshot(s, dest, 60_000)
    assert Path.wildcard(dest <> ".tmp-*") == []
  end

  test "mix polianka.snapshot --local", %{tmp_dir: dir} do
    {:ok, s} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: EventStore,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    try do
      {:ok, _} = EventStore.append(s, "t", [ev(1)])
      dest = Path.join(dir, "out.db")
      Mix.shell(Mix.Shell.Process)
      info = Mix.Tasks.Polianka.Snapshot.run([dest, "--local"])
      assert info.events == 1
      assert_received {:mix_shell, :info, [json]}
      assert JSON.decode!(json)["events"] == 1
      assert_raise Mix.Error, ~r/exists/, fn -> Mix.Tasks.Polianka.Snapshot.run([dest, "--local"]) end
    after
      Mix.shell(Mix.Shell.IO)
      GenServer.stop(s)
    end
  end

  test "scripts/db-snapshot.sh: the rpc expression it sends works in the node", %{tmp_dir: dir} do
    # fake bin/polianka: record the `rpc` expression, then evaluate it here (the "node")
    bin = Path.join(dir, "fake-polianka")
    File.write!(bin, "#!/bin/sh\n[ \"$1\" = rpc ] || exit 9\nprintf '%s' \"$2\" > \"$0.expr\"\n")
    File.chmod!(bin, 0o755)
    dest = Path.join(dir, "it's a \"snap\" $x.db")
    {_, 0} = System.cmd("bash", ["scripts/db-snapshot.sh", dest], env: [{"POLIANKA_BIN", bin}])
    expr = File.read!(bin <> ".expr")

    {:ok, s} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: EventStore,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    try do
      {:ok, _} = EventStore.append(s, "t", [ev(1)])
      out = ExUnit.CaptureIO.capture_io(fn -> Code.eval_string(expr) end)
      assert JSON.decode!(out)["events"] == 1
      assert File.exists?(dest)

      {_, 1} =
        System.cmd("bash", ["scripts/db-snapshot.sh", dest], env: [{"POLIANKA_BIN", bin}], stderr_to_stdout: true)
    after
      GenServer.stop(s)
    end
  end
end
