defmodule Polianka.BackupStatusTest do
  use ExUnit.Case, async: false
  alias Polianka.BackupStatus

  setup do
    root = Path.join(System.tmp_dir!(), "bkstatus-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "backups"))
    File.mkdir_p!(Path.join(root, "segments"))
    store = :"bk_store_#{System.unique_integer([:positive])}"
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, store: store}
  end

  defp conf(root, store, hours \\ [3, 9, 15, 21]) do
    BackupStatus.configure(store, %{
      dir: root,
      backups_dir: Path.join(root, "backups"),
      segments_dir: Path.join(root, "segments"),
      backup_hours: hours
    })
  end

  test "schedule gap" do
    assert BackupStatus.schedule_ms([3, 9, 15, 21]) == 6 * 3_600_000
    assert BackupStatus.schedule_ms([3]) == 24 * 3_600_000
    assert BackupStatus.schedule_ms([1, 2]) == 23 * 3_600_000
    assert BackupStatus.schedule_ms([]) == nil
  end

  test "unconfigured store reports nil" do
    assert BackupStatus.report(:no_such_store) == nil
  end

  test "recorded snapshot and segment, fresh and stale", %{root: root, store: store} do
    conf(root, store)
    now = System.system_time(:millisecond)
    BackupStatus.snapshot(store, "/b/core-1.db", 1234)
    BackupStatus.segment(store, "/s/x.jsonl.zst")
    r = BackupStatus.report(store, now)
    assert r.dir == root
    assert r.snapshot.file == "/b/core-1.db" and r.snapshot.bytes == 1234
    assert r.segments.last_file == "/s/x.jsonl.zst"
    refute r.stale
    # 11 min later: segments stale, snapshot not
    r = BackupStatus.report(store, now + 11 * 60_000)
    assert r.stale and r.stale_segments and not r.stale_snapshot
    # 8 h later: snapshot stale too (6 h + 2 h)
    r = BackupStatus.report(store, now + 8 * 3_600_000 + 1000)
    assert r.stale_snapshot
    r = BackupStatus.report(store, now + 7 * 3_600_000)
    refute r.stale_snapshot
  end

  test "nothing-new segment checks keep segments fresh, file stays", %{root: root, store: store} do
    conf(root, store)
    BackupStatus.segment(store, "/s/a.jsonl.zst")
    BackupStatus.segment(store, nil)
    r = BackupStatus.report(store)
    assert r.segments.last_file == "/s/a.jsonl.zst"
    refute r.stale_segments
  end

  test "falls back to the newest backup file before anything is recorded", %{root: root, store: store} do
    conf(root, store)
    f = Path.join([root, "backups", "core-20260101.db"])
    File.write!(f, "abcd")
    File.write!(Path.join([root, "backups", "x.tmp-1"]), "zz")
    now = System.system_time(:millisecond)
    # the first report starts the background scan and does not wait for it
    assert BackupStatus.report(store, now).snapshot == nil
    r = settle(fn -> BackupStatus.report(store, now) end, &(&1.snapshot != nil))
    assert r.snapshot.file == f and r.snapshot.bytes == 4
    assert r.segments.last_file == nil
    # cached: a newer file is not seen within 60 s
    File.write!(Path.join([root, "backups", "core-20260102.db"]), "abcdef")
    assert BackupStatus.report(store, now + 1000).snapshot.file == f
    # past 60 s the last value is served at once while the refresh runs
    assert BackupStatus.report(store, now + 61_000).snapshot.file == f
  end

  test "the record scan runs in the background, once, never in the caller", %{root: root, store: store} do
    counter = :counters.new(1, [])

    scan = fn ->
      :counters.add(counter, 1, 1)
      Process.sleep(300)
      %{files: 7, first_rowid: 1, last_rowid: 9, bytes: 42}
    end

    BackupStatus.configure(store, %{
      dir: root,
      backups_dir: Path.join(root, "backups"),
      segments_dir: Path.join(root, "segments"),
      backup_hours: [3],
      record_fun: scan
    })

    now = System.system_time(:millisecond)
    {us, r} = :timer.tc(fn -> BackupStatus.report(store, now) end)
    assert r.record == nil
    assert us < 200_000

    # concurrent reports while the pass runs start no second pass
    for _ <- 1..5, do: BackupStatus.report(store, now)
    assert %{files: 7, bytes: 42} = settle(fn -> BackupStatus.report(store, now).record end)
    assert :counters.get(counter, 1) == 1

    # past 60 s the last value is served at once, and one new pass runs
    assert BackupStatus.report(store, now + 61_000).record.files == 7
    settle(fn -> :counters.get(counter, 1) == 2 end, & &1)
    assert :counters.get(counter, 1) == 2
  end

  # background passes finish in milliseconds: poll the report until the value is there
  defp settle(fun, done? \\ &(&1 != nil), tries \\ 300) do
    v = fun.()

    cond do
      done?.(v) or tries == 0 ->
        v

      true ->
        Process.sleep(10)
        settle(fun, done?, tries - 1)
    end
  end

  test "never-done counts as stale only after the limit since start", %{root: root, store: store} do
    conf(root, store)
    now = System.system_time(:millisecond)
    refute BackupStatus.report(store, now).stale
    assert BackupStatus.report(store, now + 11 * 60_000).stale_segments
  end

  test "event store records segments and snapshots; health includes backup", %{root: root} do
    name = :"bk_es_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      Polianka.EventStore.start_link(
        name: name,
        path: Path.join(root, "db/core.db"),
        backup_dir: root,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil
      )

    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    ev = %{
      "type" => "note",
      "class" => "fact",
      "node" => "n1",
      "ts" => "2026-11-20T10:00:00.000Z",
      "payload" => %{"x" => 1}
    }

    {:ok, _} = Polianka.EventStore.append(name, "t", [ev])
    {:ok, _} = Polianka.EventStore.export_segments(name)
    r = BackupStatus.report(name)
    assert r.segments.last_file =~ ".jsonl.zst"
    {:ok, info} = Polianka.EventStore.backup_now(name)
    r = BackupStatus.report(name)
    assert r.snapshot.file == info.file and r.snapshot.bytes == info.bytes
    assert r.backup_hours == []
    refute r.stale_snapshot
    assert JSON.encode!(r)
  end

  test "blob mirror records passes", %{root: root} do
    src = Path.join(root, "src")
    File.mkdir_p!(Path.join(src, "ab"))
    File.write!(Path.join([src, "ab", "cdef"]), "blob")
    name = :"bk_bm_#{System.unique_integer([:positive])}"

    {:ok, _} =
      Polianka.EventStore.BlobMirror.start_link(name: name, src: src, dst: Path.join(root, "dst"), first_ms: 3_600_000)

    {:ok, 1, 0} = Polianka.EventStore.BlobMirror.sync(name)
    b = :persistent_term.get({BackupStatus, :blob_mirror})
    assert b.copied == 1 and b.failed == 0 and b.dst == Path.join(root, "dst")
  end
end
