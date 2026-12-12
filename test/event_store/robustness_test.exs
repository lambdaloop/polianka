defmodule Polianka.EventStore.RobustnessTest do
  @moduledoc "Review items: lease fencing, takeover, FULL, per-request savepoints, disk levels, backups, read caps."
  use ExUnit.Case, async: true
  alias Polianka.EventStore
  alias Polianka.EventStore.{Backup, Disk, Reader, Sql}
  alias Exqlite.Sqlite3

  @moduletag :tmp_dir
  @gb 1_000_000_000
  @tb 1_000 * @gb

  defp opts(dir, extra),
    do:
      Keyword.merge(
        [path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000],
        extra
      )

  defp start(dir, extra \\ []) do
    {:ok, pid} = EventStore.start_link(opts(dir, extra))
    :ok = EventStore.await_ready(pid, 10_000)
    pid
  end

  defp ev(type, payload \\ %{}), do: %{"type" => type, "payload" => payload}

  defp with_db(path, fun) do
    {:ok, db} = Sqlite3.open(path)

    try do
      fun.(db)
    after
      Sqlite3.close(db)
    end
  end

  # ------------------------------------------------------------------ lease

  test "init returns at once while the file is locked; calls get {:locked, _} after lock_wait", %{tmp_dir: dir} do
    s = start(dir)
    Process.flag(:trap_exit, true)
    {us, {:ok, s2}} = :timer.tc(fn -> EventStore.start_link(opts(dir, lock_wait: 3_000)) end)
    # well under lock_wait: init does not block on the lock (NFS opens are slow under load)
    assert us < 1_500_000
    assert {:error, {:locked, msg}} = EventStore.append(s2, "t", [ev("a.x")])
    # same VM: unix-excl grants the lock, the lease refuses; other OS processes get "locked"
    assert msg =~ ~r/locked|leased/
    assert_receive {:EXIT, ^s2, {:locked, _}}, 10_000
    GenServer.stop(s)
    assert Process.alive?(start(dir))
  end

  test "starting: :fail answers {:error, :starting} while the store opens", %{tmp_dir: dir} do
    s = start(dir)
    Process.flag(:trap_exit, true)
    {:ok, s2} = EventStore.start_link(opts(dir, lock_wait: 1_000, starting: :fail))
    assert {:error, :starting} = EventStore.append(s2, "t", [ev("a.x")])
    GenServer.stop(s)
  end

  test "fencing: a lease rewritten under us stops the writer before it commits", %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    s = start(dir)
    {:ok, [1]} = EventStore.append(s, "t", [ev("a.x")])
    {:ok, _} = EventStore.call(s, {:q, "UPDATE lease SET boot = 'someone-else', os_pid = '1'", []}, 5_000)
    assert {:error, :lease_lost} = EventStore.append(s, "t", [ev("a.y")])
    assert_receive {:EXIT, ^s, {:lease_lost, _}}, 5_000
    with_db(Path.join(dir, "core.db"), fn db -> assert {:ok, 1} = Sql.one(db, "SELECT count(*) FROM events") end)
  end

  test "fencing: the heartbeat notices a lost lease with no writes pending", %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    s = start(dir, heartbeat_ms: 100)
    {:ok, _} = EventStore.call(s, {:q, "UPDATE lease SET boot = 'someone-else'", []}, 5_000)
    assert_receive {:EXIT, ^s, {:lease_lost, _}}, 5_000
  end

  defp fake_lease(dir, pid) do
    {:ok, h} = :inet.gethostname()
    s = start(dir)
    {:ok, _} = EventStore.append(s, "t", [ev("a.x")])
    GenServer.stop(s)
    # what a kill -9 leaves behind: a fresh heartbeat from a pid that is gone
    with_db(Path.join(dir, "core.db"), fn db ->
      :ok =
        Sqlite3.execute(
          db,
          "UPDATE lease SET host = '#{h}', os_pid = '#{pid}', boot = 'dead', heartbeat_ms = #{EventStore.now_ms()}"
        )
    end)
  end

  test "takeover: a fresh lease of a dead pid on this host is taken at once (no 30 s wait)", %{tmp_dir: dir} do
    fake_lease(dir, 4_000_000)
    refute EventStore.pid_alive?("4000000")
    # state, not wall time: start/2 waits for ready within 10 s, well under the 30 s stale window.
    # A takeover that waited out the lease fails here, while a loaded machine only slows the open.
    s = start(dir, stale_ms: 30_000)
    assert {:ok, [2]} = EventStore.append(s, "t", [ev("a.y")])
  end

  test "takeover: a fresh lease of a live pid on this host is respected", %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    fake_lease(dir, 1)
    {:ok, s} = EventStore.start_link(opts(dir, stale_ms: 30_000, lock_wait: 1_200))
    assert {:error, {:locked, msg}} = EventStore.append(s, "t", [ev("a.y")])
    assert msg =~ "leased by"
  end

  @tag timeout: 120_000
  test "kill -9 of a real writer OS process: restart is ready in seconds", %{tmp_dir: dir} do
    paths = Path.wildcard(Path.join([Mix.Project.build_path(), "lib", "*", "ebin"]))
    db = Path.join(dir, "core.db")

    script = """
    {:ok, s} = Polianka.EventStore.start_link(path: #{inspect(db)}, name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil)
    :ok = Polianka.EventStore.await_ready(s, 30_000)
    {:ok, _} = Polianka.EventStore.append(s, "t", [%{"type" => "a.x", "payload" => %{}}])
    IO.puts("READY " <> System.pid())
    Process.sleep(:infinity)
    """

    port =
      Port.open({:spawn_executable, System.find_executable("elixir")}, [
        :binary,
        :exit_status,
        args: Enum.flat_map(paths, &["-pa", &1]) ++ ["-e", script]
      ])

    os_pid = wait_ready(port, "")
    {_, 0} = System.cmd("kill", ["-9", os_pid])
    assert_receive {^port, {:exit_status, _}}, 10_000

    {us, s} = :timer.tc(fn -> start(dir, stale_ms: 30_000, lock_wait: 20_000) end)
    assert us < 5_000_000, "restart took #{div(us, 1000)} ms"
    assert Reader.last_seq(s, "t") == 1
  end

  defp wait_ready(port, buf) do
    receive do
      {^port, {:data, d}} ->
        buf = buf <> d

        case Regex.run(~r/READY (\d+)/, buf) do
          [_, pid] -> pid
          _ -> wait_ready(port, buf)
        end

      {^port, {:exit_status, st}} ->
        flunk("writer process exited #{st}: #{buf}")
    after
      60_000 -> flunk("writer process not ready: #{buf}")
    end
  end

  # -------------------------------------------------------------- batches

  test "a payload that does not encode is refused in the caller; the store keeps working", %{tmp_dir: dir} do
    s = start(dir)
    assert {:error, :bad_event} = EventStore.append(s, "t", [ev("a.x", %{"pid" => self()})])

    assert {:error, :bad_event} =
             EventStore.append_raw(s, [%{"topic" => "t", "type" => "a.x", "payload" => %{"f" => {1, 2}}}])

    assert {:ok, [1]} = EventStore.append(s, "t", [ev("a.x")])
  end

  test "one failing request in a group commit does not roll back the others", %{tmp_dir: dir} do
    s = start(dir)
    {:ok, [1]} = EventStore.append(s, "t", [ev("a.x")])
    :sys.suspend(s)
    me = self()

    tasks =
      [
        fn -> EventStore.append(s, "u", [ev("a.x")]) end,
        fn -> EventStore.append_raw(s, [%{"topic" => "t", "seq" => 1, "type" => "a.x", "payload" => %{}}]) end,
        fn -> EventStore.append(s, "v", [ev("a.x"), ev("a.y")]) end
      ]
      |> Enum.map(fn f ->
        Task.async(fn ->
          send(me, :sent)
          f.()
        end)
      end)

    for _ <- tasks, do: assert_receive(:sent)
    Process.sleep(50)
    :sys.resume(s)
    assert [{:ok, [1]}, {:error, {:seq_conflict, "t", 1, 1}}, {:ok, [1, 2]}] = Enum.map(tasks, &Task.await/1)
    assert Reader.count(s) == 4
  end

  test "renumber only when asked: restore conflicts error, renumber: true maps seqs", %{tmp_dir: dir} do
    s = start(dir)
    {:ok, [1, 2]} = EventStore.append(s, "t", [ev("a.x"), ev("a.y")])
    raw = %{"topic" => "t", "seq" => 2, "type" => "a.z", "payload" => %{}}
    assert {:error, {:seq_conflict, "t", 2, 2}} = EventStore.append_raw(s, [raw])
    assert {:ok, [3]} = EventStore.append_raw(s, [raw], [], 5_000, renumber: true)
  end

  test "SQLITE_FULL: the batch fails with :full, banner set, writes resume when space returns", %{tmp_dir: dir} do
    s = start(dir, heartbeat_ms: 100)
    {:ok, [n]} = Reader.q(s, "PRAGMA page_count", [], 5_000) |> then(fn {:ok, [r]} -> {:ok, r} end)
    {:ok, _} = EventStore.call(s, {:q, "PRAGMA max_page_count = #{n + 2}", []}, 5_000)
    # random bytes: zstd (default on) would shrink a run of "x" to a few pages and the write would fit
    big = 150_000 |> :crypto.strong_rand_bytes() |> Base.encode64()
    assert {:error, :full} = EventStore.append(s, "t", [ev("a.x", %{"b" => big})])
    assert EventStore.banner(s) =~ ~r/full|space/i
    {:ok, _} = EventStore.call(s, {:q, "PRAGMA max_page_count = 1073741823", []}, 5_000)
    Process.sleep(400)
    assert {:ok, [1]} = EventStore.append(s, "t", [ev("a.x", %{"b" => big})])
  end

  test "Sql classifies FULL and IOERR messages" do
    assert Sql.full?("database or disk is full")
    assert Sql.full?("No space left on device")
    assert Sql.ioerr?("disk I/O error")
    refute Sql.full?("UNIQUE constraint failed: events.id")
    refute Sql.ioerr?("UNIQUE constraint failed: events.id")
  end

  # ----------------------------------------------------------------- disk

  test "disk levels are absolute bytes: a 200 TB share at 4.3 % free is fine" do
    assert Disk.level(%{size: 200 * @tb, avail: round(200 * @tb * 0.043)}) == :ok
    assert Disk.level(%{size: 2 * @tb, avail: 90 * @gb}) == :warn
    assert Disk.level(%{size: 500 * @gb, avail: 19 * @gb}) == :low
    # 2 % of a 2 PB share is 40 TB: below that is low even with 30 TB free
    assert Disk.level(%{size: 2_000 * @tb, avail: 30 * @tb}) == :low
  end

  test "df -Pk output parses to bytes (fake df of the 200 TB var/data share)" do
    out = """
    Filesystem                1024-blocks          Used     Available Capacity Mounted on
    nfs:/groups/karashchuk 214748364800 205514186342 9234178458      96% /groups/karashchuk
    """

    assert {:ok, %{size: size, avail: avail} = i} = Disk.parse_df(out)
    assert size == 214_748_364_800 * 1024 and avail == 9_234_178_458 * 1024
    assert Disk.pct(i) == 4.3
    assert Disk.level(i) == :ok
    assert {:error, {:bad_df, _}} = Disk.parse_df("df: /nope: No such file or directory\n")
  end

  test "fake df through the store: 4.3 % of 200 TB ok; 10 GB free low, spawns, segments and backups stop", %{
    tmp_dir: dir
  } do
    df = fn _ -> {:ok, %{size: 200 * @tb, avail: round(200 * @tb * 0.043)}} end
    s = start(dir, df: df)
    assert {:ok, %{pct: 4.3}} = EventStore.check_disk(s)
    assert EventStore.spawns_allowed?(s)
    assert EventStore.banner(s) == nil

    s2 = start(Path.join(dir, "b"), df: fn _ -> {:ok, %{size: 1 * @tb, avail: 10 * @gb}} end)
    {:ok, _} = EventStore.append(s2, "t", [ev("a.x")])
    assert {:low, %{avail: _}} = EventStore.check_disk(s2)
    refute EventStore.spawns_allowed?(s2)
    assert EventStore.banner(s2) =~ "10.0 GB free"
    assert {:error, :disk_low} = EventStore.backup_now(s2)
    assert {:error, :disk_low} = EventStore.export_segments(s2)
    assert {:ok, [2]} = EventStore.append(s2, "t", [ev("a.y")])
  end

  # --------------------------------------------------------------- backups

  test "backups go to backup_dir, are verified, and a bad snapshot is rejected", %{tmp_dir: dir} do
    bdir = Path.join(dir, "elsewhere")
    s = start(Path.join(dir, "db"), backup_dir: bdir)
    for i <- 1..5, do: {:ok, _} = EventStore.append(s, "t", Enum.map(1..100, &ev("a.x", %{"i" => i, "j" => &1})))
    assert {:ok, %{file: file, verified: true, events: 500}} = EventStore.backup_now(s)
    assert Path.dirname(file) == Path.join(bdir, "backups")
    assert Backup.verify(file, 500) == :ok
    assert {:error, {:verify_failed, 500, 501}} = Backup.verify(file, 501)
    junk = Path.join(dir, "junk.db")
    File.write!(junk, String.duplicate("not sqlite", 1000))
    assert {:error, _} = Backup.verify(junk, 0)
  end

  # ----------------------------------------------------------------- reads

  test "reads are capped at 1000 rows; worst page of a 30k-event topic is measured", %{tmp_dir: dir} do
    s = start(dir)
    payload = %{"text" => String.duplicate("y", 1_000)}
    for _ <- 1..30, do: {:ok, _} = EventStore.append(s, "big", Enum.map(1..1_000, fn _ -> ev("a.x", payload) end))
    {:ok, _} = EventStore.append(s, "small", [ev("a.x")])

    assert {:ok, page} = Reader.read(s, "big", 0, 50_000)
    assert length(page) == 1_000

    times =
      for after_seq <- [0, 10_000, 28_999] do
        {us, {:ok, p}} = :timer.tc(fn -> Reader.read(s, "big", after_seq, 1_000) end)
        assert length(p) in [1, 1_000]
        us
      end

    # time the writer call alone (no decode) for the worst page of a topic stream and of :all
    stream_sql =
      "SELECT #{Enum.join(Sql.event_cols(), ", ")} FROM events WHERE topic = ?3 AND seq > ?1 ORDER BY seq LIMIT ?2"

    {w1, {:ok, r}} = :timer.tc(fn -> Reader.q(s, stream_sql, [28_000, 1_000, "big"], 10_000) end)
    assert length(r) == 1_000
    worst = Enum.max([w1 | times])

    IO.puts(
      "\n[read pages] read/4 #{inspect(Enum.map(times, &div(&1, 1000)))} ms; stream page #{div(w1, 1000)} ms; worst #{div(worst, 1000)} ms"
    )

    assert worst < 500_000

    n = :counters.new(1, [])
    assert :ok = Reader.stream(s, "small", fn _ -> :counters.add(n, 1, 1) end)
    assert :counters.get(n, 1) == 1
    assert :ok = Reader.stream(s, "big", fn _ -> :counters.add(n, 1, 1) end)
    assert :counters.get(n, 1) == 30_001
  end

  test "entities page 500 at a time and return every row", %{tmp_dir: dir} do
    s = start(dir)
    rows = for i <- 1..1_234, do: {"k", "id#{i}", "t", %{"i" => i}}
    :ok = EventStore.entity_put_many(s, rows)
    got = Reader.entities(s, "k", "t")
    assert length(got) == 1_234
    assert Enum.map(got, fn {_, m} -> m["i"] end) == Enum.to_list(1..1_234)
  end

  test "ext_seq is stored, indexed and last_ext_seq/2 returns the max", %{tmp_dir: dir} do
    s = start(dir)
    assert Reader.last_ext_seq(s, "t") == 0

    {:ok, _} =
      EventStore.append(s, "t", [Map.put(ev("a.x"), "ext_seq", 7), Map.put(ev("a.y"), "ext_seq", 9), ev("a.z")])

    assert EventStore.last_ext_seq(s, "t") == 9
    assert {:ok, [_, %{"ext_seq" => 9}, e3]} = Reader.read(s, "t", 0, 10)
    refute Map.has_key?(e3, "ext_seq")

    {:ok, plan} =
      Reader.q(
        s,
        "EXPLAIN QUERY PLAN SELECT max(ext_seq) FROM events WHERE topic = ?1 AND ext_seq IS NOT NULL",
        ["t"],
        5_000
      )

    assert inspect(plan) =~ "events_ext_seq"
  end
end
