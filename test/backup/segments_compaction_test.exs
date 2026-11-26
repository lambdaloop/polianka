defmodule Polianka.EventStore.SegmentsCompactionTest do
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

  # minute files for two past days and today, 5 events each, written with chosen stamps
  defp fixture(dir) do
    a = start(Path.join(dir, "a"))
    seg = Path.join(dir, "seg")
    File.mkdir_p!(seg)

    for i <- 1..30, do: {:ok, _} = EventStore.append(a, "t", [%{"type" => "a.x", "payload" => %{"i" => i}}])
    {:ok, rows} = Reader.q(a, "SELECT #{Enum.join(Sql.event_cols(), ", ")} FROM events ORDER BY rowid", [], 30_000)
    stamps = ["202601010100", "202601010101", "202601010102", "202601020100", "202601020101", "202601020102"]

    rows
    |> Enum.chunk_every(5)
    |> Enum.zip(stamps)
    |> Enum.each(fn {chunk, st} ->
      f = hd(hd(chunk))
      l = hd(List.last(chunk))

      File.write!(
        Path.join(seg, "#{st}-#{f}-#{l}.jsonl.zst"),
        EventStore.zstd(Enum.map(chunk, fn r -> [JSON.encode!(Map.new(Enum.zip(Sql.event_cols(), r))), ?\n] end))
      )
    end)

    {a, seg}
  end

  defp restored(dir, seg) do
    b = start(Path.join(dir, "b#{System.unique_integer([:positive])}"))
    {:ok, _} = Segments.restore(seg, b)
    {:ok, rows} = Reader.q(b, "SELECT rowid, id, topic, seq, payload FROM events ORDER BY rowid", [], 30_000)
    rows
  end

  test "compacted set restores to the same rows; today's files stay", %{tmp_dir: dir} do
    {_a, seg} = fixture(dir)
    before = restored(dir, seg)
    assert length(before) == 30
    assert {:ok, plan} = Segments.compact_days(seg, today: ~D[2026-01-02])
    assert [%{date: "20260101", files: 3, rows: 15, applied: true}] = plan
    names = Segments.infos(seg)
    assert Enum.map(names, & &1.kind) == [:day, :minute, :minute, :minute]
    assert restored(dir, seg) == before
    assert {:ok, [%{date: "20260102", files: 3}]} = Segments.compact_days(seg, today: ~D[2026-01-03])
    assert Enum.map(Segments.infos(seg), & &1.kind) == [:day, :day]
    assert restored(dir, seg) == before
  end

  test "dry run changes nothing", %{tmp_dir: dir} do
    {_a, seg} = fixture(dir)
    names = File.ls!(seg)

    assert {:ok, [%{applied: false}, %{applied: false}]} =
             Segments.compact_days(seg, today: ~D[2026-02-01], apply: false)

    assert File.ls!(seg) == names
  end

  test "an interrupted compaction leaves the minute files and a rerun finishes", %{tmp_dir: dir} do
    {_a, seg} = fixture(dir)
    before = restored(dir, seg)
    assert {:ok, [%{applied: false}]} = Segments.compact_days(seg, today: ~D[2026-01-02], crash_at: :before_delete)
    kinds = Enum.map(Segments.infos(seg), & &1.kind)
    assert Enum.count(kinds, &(&1 == :minute)) == 6
    # a day file beside its minute files must not duplicate rows on restore
    assert restored(dir, seg) == before
    assert {:ok, [%{applied: true}]} = Segments.compact_days(seg, today: ~D[2026-01-02])
    assert Enum.count(Segments.infos(seg), &(&1.kind == :minute)) == 3
    assert restored(dir, seg) == before
  end

  test "a leftover temp file from a cut write is ignored", %{tmp_dir: dir} do
    {_a, seg} = fixture(dir)
    File.write!(Path.join(seg, "day-20260101-1-15.jsonl.zst.tmp123"), "garbage")
    assert {:ok, [%{applied: true}]} = Segments.compact_days(seg, today: ~D[2026-01-02])
    assert length(Segments.files(seg)) == 4
  end
end
