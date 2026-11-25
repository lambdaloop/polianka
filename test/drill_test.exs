defmodule Polianka.DrillTest do
  use ExUnit.Case, async: true
  alias Polianka.{Drill, Growth}
  alias Polianka.EventStore
  @moduletag :tmp_dir

  defp ev(i), do: %{"type" => "a.x", "payload" => %{"i" => i}}

  defp setup_store(dir) do
    {:ok, s} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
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
    live = fn sql, p -> Polianka.EventStore.Reader.q(s, sql, p, 5_000) end
    res = Drill.run(%{backups_dir: bdir, segments_dir: segdir, mirror_dir: Path.join(dir, "mirror"), scratch: Path.join(dir, "scratch"), live: live})
    assert res.ok, inspect(res.problems)
    assert res.events == 120 and res.replayed == 4 and res.restored_rowid == 124
    assert length(res.parity) == 3 and Enum.all?(res.parity, & &1.match)
    refute File.exists?(Path.join(dir, "scratch"))
  end

  test "reports a missing mirror blob and a bad newest copy", %{tmp_dir: dir} do
    {s, segdir} = setup_store(dir)
    {:ok, %{file: file}} = EventStore.backup_now(s)
    bdir = Path.dirname(file)
    raw = Path.join(dir, "raw.db")
    :ok = Polianka.EventStore.Backup.extract(file, raw)
    {:ok, db} = Exqlite.Sqlite3.open(raw)
    Polianka.EventStore.Sql.exec!(db, "INSERT INTO blobs(sha256, bytes, stored_bytes, origin, created_at) VALUES ('abcdef', 1, 1, 'x', 'now')")
    Exqlite.Sqlite3.close(db)
    Polianka.EventStore.Backup.compress(raw, Path.join(bdir, "core-209901010000.db.zst"))
    # a still newer, undecodable copy is skipped
    File.write!(Path.join(bdir, "core-209901020000.db.zst"), "garbage")
    res = Drill.run(%{backups_dir: bdir, segments_dir: segdir, mirror_dir: Path.join(dir, "mirror"), scratch: Path.join(dir, "sc")})
    refute res.ok
    assert Enum.any?(res.problems, &(&1 =~ "bad copy"))
    assert Enum.any?(res.problems, &(&1 =~ "blobs missing"))
    assert res.copy == "core-209901010000.db.zst"
  end

  test "no copy at all is a failed drill", %{tmp_dir: dir} do
    res = Drill.run(%{backups_dir: Path.join(dir, "none"), scratch: Path.join(dir, "sc")})
    refute res.ok
  end

  test "growth rates, disks and alarm" do
    day = 86_400_000
    samples = [%{"at_ms" => 0, "sizes" => %{"a" => 100, "b" => 5}}, %{"at_ms" => 2 * day, "sizes" => %{"a" => 300, "b" => 5}}]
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
end
