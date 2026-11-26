defmodule Polianka.EventStore.SegmentsBaseTest do
  use ExUnit.Case, async: true
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Segments, Sql}

  @moduletag :tmp_dir

  defp start(dir) do
    {:ok, pid} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    :ok = EventStore.await_ready(pid, 10_000)
    pid
  end

  defp ev(i), do: %{"type" => "a.x", "payload" => %{"i" => i}}

  defp fill(s, from, to), do: for(i <- from..to, do: {:ok, _} = EventStore.append(s, "t#{rem(i, 3)}", [ev(i)]))

  defp reader(s), do: fn sql, params -> EventStore.pool_read(s, sql, params, 30_000) end

  # a store whose first 50 events have no segment (the production gap), then minute segments
  defp gapped(dir) do
    a = start(Path.join(dir, "a"))
    fill(a, 1, 50)
    # pretend the first 50 were never exported: remember the mark, export the rest
    {:ok, _} =
      EventStore.call(a, {:q, "INSERT OR REPLACE INTO meta (k, v) VALUES ('segment_last_rowid', '50')", []}, 5_000)

    a
  end

  test "base + minute segments restore into an empty store equal to core.db", %{tmp_dir: dir} do
    a = start(Path.join(dir, "a"))
    fill(a, 1, 50)
    seg = EventStore.info(a).segments_dir
    # minute files for 51..90 only: build them by exporting everything, then moving the first file aside
    fill(a, 51, 90)
    assert {:ok, 90} = EventStore.export_segments(a)
    [all] = Segments.files(seg)
    rows = Segments.read_file(all)
    File.rm!(all)
    cols = Sql.event_cols()
    tail = rows |> Enum.filter(&(&1["rowid"] > 50)) |> Enum.map(fn r -> Enum.map(cols, &r[&1]) end)
    assert {:ok, 90, _} = Segments.write(seg, tail)

    # without the base the restore misses the first 50
    b0 = start(Path.join(dir, "b0"))
    assert {:ok, %{events: 40}} = Segments.restore(seg, b0)

    assert {:ok, %{files: 3, rows: 50, upto: 50}} = Segments.export_base(reader(a), seg, rows: 20)

    assert [%{kind: :base, first: 1, last: 20}, %{kind: :base}, %{kind: :base, last: 50}, %{kind: :minute, first: 51}] =
             Segments.infos(seg)

    assert %{ok: true, uncovered: 0, rows: 90} = Segments.verify_coverage(reader(a), seg)

    b = start(Path.join(dir, "b"))
    assert {:ok, %{events: 90}} = Segments.restore(seg, b)
    assert Segments.summary(a) == Segments.summary(b)
    assert Reader.last_seq(b, "t1") == Reader.last_seq(a, "t1")
    {:ok, ids_a} = Reader.q(a, "SELECT rowid, id, seq FROM events ORDER BY rowid", [], 30_000)
    {:ok, ids_b} = Reader.q(b, "SELECT rowid, id, seq FROM events ORDER BY rowid", [], 30_000)
    assert ids_a == ids_b
  end

  test "base export resumes and is a no-op once done; no segments needs :upto", %{tmp_dir: dir} do
    a = gapped(dir)
    seg = Path.join(dir, "seg")
    assert {:error, :no_segments} = Segments.export_base(reader(a), seg)
    assert {:ok, %{rows: 50, files: 3}} = Segments.export_base(reader(a), seg, upto: 50, rows: 20)
    assert {:ok, %{rows: 0, files: 0, upto: 50}} = Segments.export_base(reader(a), seg, upto: 50, rows: 20)
    fill(a, 51, 60)
    assert {:ok, %{rows: 10}} = Segments.export_base(reader(a), seg, upto: 60, rows: 20)
  end

  test "verify_coverage reports rows no file covers", %{tmp_dir: dir} do
    a = gapped(dir)
    seg = Path.join(dir, "seg")
    {:ok, _} = Segments.export_base(reader(a), seg, upto: 30, rows: 10)
    fill(a, 51, 60)
    assert {:ok, 60} = EventStore.export_segments(a)
    sd = EventStore.info(a).segments_dir
    [all] = Segments.files(sd)
    cols = Sql.event_cols()

    tail =
      all |> Segments.read_file() |> Enum.filter(&(&1["rowid"] > 50)) |> Enum.map(fn r -> Enum.map(cols, &r[&1]) end)

    File.rm!(all)
    {:ok, 60, _} = Segments.write(sd, tail)
    File.cp_r!(seg, sd)
    # rows 31..50 are in no file
    assert %{ok: false, uncovered: 20} = Segments.verify_coverage(reader(a), sd)
  end
end
