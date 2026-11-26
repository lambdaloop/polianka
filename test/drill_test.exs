defmodule Polianka.DrillTest do
  use ExUnit.Case, async: true
  alias Polianka.{Drill, Growth}
  alias Polianka.EventStore
  alias Polianka.EventStore.{Backup, Reader, Sql}
  @moduletag :tmp_dir

  defp ev(i), do: %{"type" => "a.x", "payload" => %{"i" => i}}

  defp setup_store(dir) do
    {:ok, s} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    for t <- ["t1", "t2", "t3", "t4"], do: {:ok, _} = EventStore.append(s, t, Enum.map(1..30, &ev/1))
    {s, EventStore.info(s).segments_dir}
  end

  test "restores the newest copy, replays segments, parity and blobs", %{tmp_dir: dir} do
    {s, segdir} = setup_store(dir)
    {:ok, 120} = EventStore.export_segments(s)
    assert {:ok, %{file: file}} = EventStore.backup_now(s)
    for t <- ["t1", "t2"], do: {:ok, _} = EventStore.append(s, t, [ev(99), ev(100)])
    {:ok, 124} = EventStore.export_segments(s)
    bdir = Path.dirname(file)
    live = fn sql, p -> Reader.q(s, sql, p, 5_000) end

    res =
      Drill.run(%{
        backups_dir: bdir,
        segments_dir: segdir,
        mirror_dir: Path.join(dir, "mirror"),
        scratch: Path.join(dir, "scratch"),
        live: live
      })

    assert res.ok, inspect(res.problems)
    assert res.events == 120 and res.replayed == 4 and res.restored_rowid == 124
    assert length(res.parity) == 4 and Enum.all?(res.parity, & &1.match)
    assert %{topic: "*", events: 124, superseded: 0} = List.last(res.parity)
    refute File.exists?(Path.join(dir, "scratch"))
  end

  test "reports a missing mirror blob and a bad newest copy", %{tmp_dir: dir} do
    {s, segdir} = setup_store(dir)
    {:ok, %{file: file}} = EventStore.backup_now(s)
    bdir = Path.dirname(file)
    raw = Path.join(dir, "raw.db")
    :ok = Backup.extract(file, raw)
    {:ok, db} = Exqlite.Sqlite3.open(raw)

    Sql.exec!(
      db,
      "INSERT INTO blobs(sha256, bytes, stored_bytes, origin, created_at) VALUES ('abcdef', 1, 1, 'x', 'now')"
    )

    Exqlite.Sqlite3.close(db)
    Backup.compress(raw, Path.join(bdir, "core-209901010000.db.zst"))
    # a still newer, undecodable copy is skipped
    File.write!(Path.join(bdir, "core-209901020000.db.zst"), "garbage")

    res =
      Drill.run(%{
        backups_dir: bdir,
        segments_dir: segdir,
        mirror_dir: Path.join(dir, "mirror"),
        scratch: Path.join(dir, "sc")
      })

    refute res.ok
    assert Enum.any?(res.problems, &(&1 =~ "bad copy"))
    assert Enum.any?(res.problems, &(&1 =~ "blobs missing"))
    assert res.copy == "core-209901010000.db.zst"
  end

  test "rows compaction deleted from live after the copy do not fail the drill", %{tmp_dir: dir} do
    s = elem(setup_store(dir), 0)
    snap = fn i -> %{"type" => "node.snapshot", "node" => "n1", "payload" => %{"i" => i}} end
    {:ok, _} = EventStore.append(s, "t1", Enum.map(1..4, snap))
    :ok = EventStore.checkpoint_put(s, "t1", 34, %{})
    {:ok, _} = EventStore.export_segments(s)
    {:ok, %{file: file}} = EventStore.backup_now(s)
    {:ok, _} = EventStore.append(s, "t1", [snap.(5)])
    {:ok, _} = EventStore.export_segments(s)
    assert %{deleted: 3} = Polianka.Compaction.run(s, EventStore.info(s).segments_dir, true)
    live = fn sql, p -> Reader.q(s, sql, p, 5_000) end

    res =
      Drill.run(%{
        backups_dir: Path.dirname(file),
        segments_dir: EventStore.info(s).segments_dir,
        scratch: Path.join(dir, "sc"),
        live: live
      })

    assert res.ok, inspect(res.problems)
    assert %{topic: "*", superseded: 5} = List.last(res.parity)
    # a restore that is missing rows live still has is a failure
    bad = fn sql, p -> if sql =~ "count(*) FROM events WHERE rowid", do: {:ok, [[99]]}, else: live.(sql, p) end

    res =
      Drill.run(%{
        backups_dir: Path.dirname(file),
        segments_dir: EventStore.info(s).segments_dir,
        scratch: Path.join(dir, "sc"),
        live: bad
      })

    refute res.ok
  end

  test "no copy at all is a failed drill", %{tmp_dir: dir} do
    res = Drill.run(%{backups_dir: Path.join(dir, "none"), scratch: Path.join(dir, "sc")})
    refute res.ok
  end

  test "growth rates, disks and alarm" do
    day = 86_400_000

    samples = [
      %{"at_ms" => 0, "sizes" => %{"a" => 100, "b" => 5}},
      %{"at_ms" => 2 * day, "sizes" => %{"a" => 300, "b" => 5}}
    ]

    r = Growth.rates(samples, 2 * day)
    assert r["a"] == %{bytes: 300, per_day: 100}
    assert Growth.rates([hd(samples)], 0)["a"].per_day == nil
    [d] = Growth.disks([%{mount: "/m", total: 1000, free: 150, names: ["a", "b"]}], r)
    assert d.alarm and d.days_left == 1.5 and d.used_pct == 85.0
    assert [%{warning: w}] = Growth.warnings(%{disks: [d]})
    assert w =~ "/m"
  end

  test "sample writes the history file", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "f"), "12345")
    rep = Growth.sample(%{"f" => Path.join(dir, "f")}, Path.join(dir, "g.json"), 1000)
    assert rep.files["f"].bytes == 5
    assert [%{"sizes" => %{"f" => 5}}] = JSON.decode!(File.read!(Path.join(dir, "g.json")))
  end

  test "two samples a day apart give every disk a days-until-full figure", %{tmp_dir: dir} do
    day = 86_400_000
    f = Path.join(dir, "f")
    g = Path.join(dir, "g.json")
    File.write!(f, "12345")
    Growth.sample(%{"f" => f}, g, 1_000)
    File.write!(f, String.duplicate("x", 1_005))
    rep = Growth.sample(%{"f" => f}, g, 1_000 + day)
    assert rep.files["f"].per_day == 1_000
    assert [%{days_left: days, free: free, mount: mount, grow_per_day: 1_000}] = rep.disks
    assert is_binary(mount) and is_float(days) and days == Float.round(free / 1_000, 1)
  end
end
