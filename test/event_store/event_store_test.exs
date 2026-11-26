defmodule Polianka.EventStoreTest do
  use ExUnit.Case, async: true
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Segments}

  @moduletag :tmp_dir

  defp start(dir, extra \\ []) do
    opts =
      [path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000]
      |> Keyword.merge(extra)

    {:ok, pid} = EventStore.start_link(opts)
    pid
  end

  defp ev(type, payload \\ %{}), do: %{"type" => type, "payload" => payload}

  test "append assigns per-topic seqs, read/stream/last_seq/topics", %{tmp_dir: dir} do
    s = start(dir)
    assert {:ok, [1, 2]} = EventStore.append(s, "t1", [ev("a.x", %{"n" => 1}), ev("a.y")])
    assert {:ok, [1]} = EventStore.append(s, "t2", [ev("a.x")])
    assert {:ok, [3]} = EventStore.append(s, "t1", [ev("a.z")])
    assert {:ok, [e1, e2, e3]} = Reader.read(s, "t1", 0, 10)
    assert {e1["seq"], e1["type"], e1["payload"]} == {1, "a.x", %{"n" => 1}}
    assert {e2["seq"], e3["seq"]} == {2, 3}
    assert {:ok, [%{"seq" => 3}]} = Reader.read(s, "t1", 2, 10)
    assert Reader.last_seq(s, "t1") == 3
    assert Enum.sort(Reader.topics(s)) == ["t1", "t2"]
    me = self()
    assert :ok = Reader.stream(s, "t1", fn e -> send(me, {:ev, e["seq"]}) end)
    for i <- 1..3, do: assert_received({:ev, ^i})
    assert {:error, :bad_event} = EventStore.append(s, "t1", [%{"payload" => %{}}])
  end

  test "idempotent by event id", %{tmp_dir: dir} do
    s = start(dir)
    e = Map.put(ev("a.x"), "id", "e_fixed")
    assert {:ok, [1]} = EventStore.append(s, "t", [e])
    assert {:ok, [1]} = EventStore.append(s, "t", [e])
    assert Reader.count(s) == 1
  end

  test "group commit: concurrent appenders all succeed with distinct seqs", %{tmp_dir: dir} do
    s = start(dir)

    seqs =
      1..200
      |> Task.async_stream(fn i -> EventStore.append(s, "t", [ev("a.x", %{"i" => i})]) end, max_concurrency: 50)
      |> Enum.flat_map(fn {:ok, {:ok, l}} -> l end)

    assert Enum.sort(seqs) == Enum.to_list(1..200)
  end

  test "checkpoints, entities, meta survive restart", %{tmp_dir: dir} do
    s = start(dir)
    :ok = EventStore.checkpoint_put(s, "t", 7, %{state: [1, 2]})
    :ok = EventStore.entity_put(s, "session", "s1", "t", %{"name" => "x"})
    :ok = EventStore.meta_put(s, "k", "v")
    {:ok, _} = EventStore.append(s, "t", [ev("a.x")])
    GenServer.stop(s)
    s = start(dir)
    assert {7, %{state: [1, 2]}} = Reader.checkpoint_get(s, "t")
    assert %{"name" => "x"} = Reader.entity_get(s, "session", "s1")
    assert {:ok, "v"} = EventStore.meta_get(s, "k")
    assert {:ok, [2]} = EventStore.append(s, "t", [ev("a.y")])
  end

  test "lease: a second writer on the same file is refused while the first lives", %{tmp_dir: dir} do
    s = start(dir)
    # the first store must own the file before the second tries (open runs after start_link returns)
    :ok = EventStore.await_ready(s, 10_000)
    Process.flag(:trap_exit, true)
    # init never blocks: the open (and the lock wait) runs after start_link returns
    {:ok, s1} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        lock_wait: 1_500,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil
      )

    assert {:error, {:locked, _}} = EventStore.append(s1, "t", [ev("a.x")])
    assert_receive {:EXIT, ^s1, {:locked, _}}, 5_000
    GenServer.stop(s)
    s2 = start(dir)
    assert Process.alive?(s2)
  end

  test "disk check sets level and banner, low blocks spawns", %{tmp_dir: dir} do
    me = self()

    s =
      start(dir,
        df: fn _ ->
          send(me, :df)
          {:ok, %{size: 1_000_000_000_000, avail: 5_000_000_000}}
        end
      )

    assert {:low, %{pct: 0.5}} = EventStore.check_disk(s)
    assert EventStore.spawns_allowed?(s) == false
    assert EventStore.banner(s) =~ "Disk almost full"
  end

  test "segments export and restore into an empty store", %{tmp_dir: dir} do
    a = start(Path.join(dir, "a"))
    for t <- ~w(t1 t2 t3), i <- 1..30, do: {:ok, _} = EventStore.append(a, t, [ev("a.x", %{"i" => i})])
    assert {:ok, 90} = EventStore.export_segments(a)
    {:ok, _} = EventStore.append(a, "t1", [ev("a.y")])
    assert {:ok, 91} = EventStore.export_segments(a)
    assert {:ok, 91} = EventStore.export_segments(a)
    assert length(Segments.files(EventStore.info(a).segments_dir)) == 2
    seg_dir = EventStore.info(a).segments_dir
    b = start(Path.join(dir, "b"))
    assert {:ok, %{events: 91}} = Segments.restore(seg_dir, b)
    assert Segments.summary(a) == Segments.summary(b)
    assert Reader.last_seq(b, "t1") == 31
  end

  test "online backup produces a consistent copy while appends continue", %{tmp_dir: dir} do
    s = start(dir)
    for i <- 1..50, do: {:ok, _} = EventStore.append(s, "t", Enum.map(1..100, &ev("a.x", %{"i" => i, "j" => &1})))
    :ok = EventStore.entity_put(s, "session", "s1", "t", %{"a" => 1})
    task = Task.async(fn -> EventStore.backup_now(s) end)
    {:ok, _} = EventStore.append(s, "t", [ev("a.late")])
    assert {:ok, %{file: file, steps: steps}} = Task.await(task, 60_000)
    assert steps > 2
    raw = Path.join(dir, "restored.db")
    :ok = Polianka.EventStore.Backup.extract(file, raw)
    {:ok, db} = Exqlite.Sqlite3.open(raw, mode: :readonly)
    {:ok, st} = Exqlite.Sqlite3.prepare(db, "SELECT count(*) FROM events")
    {:row, [n]} = Exqlite.Sqlite3.step(db, st)
    assert n in [5000, 5001]
    {:ok, st} = Exqlite.Sqlite3.prepare(db, "SELECT count(*) FROM entities")
    assert {:row, [1]} = Exqlite.Sqlite3.step(db, st)
  end

  test "checkpoint weight scales with its size so a big chunk fills a batch alone", _ do
    assert EventStore.request_weight({:checkpoint, "t", 1, "x"}) == 1
    assert EventStore.request_weight({:checkpoint, "t", 1, :binary.copy("x", 2_000_000)}) >= 500
    assert EventStore.request_weight({:append, "t", [ev("a.x")]}) == 1
  end
end
