defmodule Polianka.BackupStatus do
  @moduledoc """
  Backup status for /health, recorded by the processes that do the work (EventStore
  for snapshots and segments, BlobMirror for blob passes) in `:persistent_term`, so a
  request never scans the backup dirs. Writes happen only on completed work (a
  snapshot, a written segment, a mirror pass) or at most once a minute, so the global
  persistent_term cost stays negligible.

  Until a snapshot or segment has been recorded since boot, the newest file in the
  dir is used, from a dir stat cached for 60 s.

  `stale` is true when the last snapshot is older than the longest gap between the
  scheduled `backup_hours` plus 2 h, or the last successful segment export (a written
  file, or a check that found nothing new) is older than 10 min.
  """

  @grace_ms 2 * 3_600_000
  @scan_ms 60_000

  defp key(store, what), do: {__MODULE__, store, what}
  defp get(store, what), do: :persistent_term.get(key(store, what), nil)
  defp put(store, what, v), do: :persistent_term.put(key(store, what), v)

  defp now_ms, do: System.system_time(:millisecond)

  @doc "EventStore init: dirs and schedule."
  def configure(store, conf), do: put(store, :conf, Map.put(conf, :started_at, now_ms()))

  @doc "A verified snapshot landed."
  def snapshot(store, file, bytes), do: put(store, :snapshot, %{at: now_ms(), file: file, bytes: bytes})

  @doc "A segment file was written (`file`), or a check found nothing to export (`nil`)."
  def segment(store, file) do
    prev = get(store, :segment) || %{}
    now = now_ms()

    # nothing-new checks run every minute: refresh at most once a minute
    if file != nil or now - Map.get(prev, :ok_at, 0) >= @scan_ms do
      v = %{ok_at: now, at: if(file, do: now, else: prev[:at]), file: file || prev[:file]}
      put(store, :segment, v)
    end

    :ok
  end

  @doc "A restore drill finished (see `Polianka.Drill`): kept in memory and in `<backups>/last-drill.json`."
  def drill(store, res) do
    rec = res |> JSON.encode!() |> JSON.decode!()
    put(store, :drill, rec)

    with %{backups_dir: dir} <- get(store, :conf) do
      Polianka.Persist.put_bytes(:drill_result, Path.join(dir, "last-drill.json"), JSON.encode!(rec))
    end

    :ok
  end

  @doc "The newest drill record (string keys), from memory or the file; `nil` when none ran."
  def last_drill(store \\ Polianka.EventStore) do
    get(store, :drill) ||
      with %{backups_dir: dir} <- get(store, :conf),
           {:ok, bin} <- File.read(Path.join(dir, "last-drill.json")),
           {:ok, rec} <- JSON.decode(bin) do
        put(store, :drill, rec)
        rec
      else
        _ -> nil
      end
  end

  @doc "A blob mirror pass finished (`error` set when the pass crashed)."
  def blob_mirror(dst, copied, failed, error \\ nil),
    do:
      :persistent_term.put({__MODULE__, :blob_mirror}, %{
        at: now_ms(),
        dst: dst,
        copied: copied,
        failed: failed,
        error: error
      })

  @doc "Status map for /health (`nil` when the store never started)."
  def report(store \\ Polianka.EventStore, now \\ nil) do
    now = now || now_ms()

    case get(store, :conf) do
      nil ->
        nil

      conf ->
        build_report(store, conf, now)
    end
  end

  defp build_report(store, conf, now) do
    snap = get(store, :snapshot) || scan(store, :snapshot, conf.backups_dir, now)
    seg = get(store, :segment) || scan(store, :segment, conf.segments_dir, now)
    limit = schedule_ms(conf.backup_hours)
    snap_stale = stale?(snap && snap.at, limit && limit + @grace_ms, conf.started_at, now)
    seg_at = seg && (seg[:ok_at] || seg[:at])
    seg_stale = stale?(seg_at, Polianka.Config.get(:backup_seg_stale_ms), conf.started_at, now)

    %{
      dir: conf.dir,
      snapshot: snap && %{at: iso(snap.at), file: snap.file, bytes: snap.bytes},
      backup_hours: conf.backup_hours,
      segments: %{
        dir: conf.segments_dir,
        last_file_at: iso(seg && seg[:at]),
        last_file: seg && seg[:file],
        last_ok_at: iso(seg_at)
      },
      blob_mirror: blob_report(),
      record: cached(store, :record, now, fn -> record(conf.segments_dir) end),
      newest_copy: snap && %{at: iso(snap.at), file: Path.basename(snap.file), bytes: snap.bytes},
      drill: drill_report(last_drill(store), now),
      stale: snap_stale or seg_stale,
      stale_snapshot: snap_stale,
      stale_segments: seg_stale
    }
  end

  defp cached(store, what, now, fun) do
    case get(store, {:scan, what}) do
      {t, v} when now - t < @scan_ms ->
        v

      _ ->
        v = fun.()
        put(store, {:scan, what}, {now, v})
        v
    end
  end

  # the complete record: files in the segments dir, rowid span and bytes
  defp record(dir) do
    infos = (File.exists?(dir) && Polianka.EventStore.Segments.infos(dir)) || []

    case infos do
      [] ->
        nil

      l ->
        bytes = Enum.sum(for i <- l, {:ok, %{size: z}} <- [File.stat(Path.join(dir, i.path))], do: z)

        %{
          files: length(l),
          first_rowid: Enum.min(Enum.map(l, & &1.first)),
          last_rowid: Enum.max(Enum.map(l, & &1.last)),
          bytes: bytes
        }
    end
  end

  defp drill_report(nil, _now), do: nil

  defp drill_report(d, now) do
    %{
      at: iso(d["at_ms"]),
      age_days: Float.round((now - d["at_ms"]) / 86_400_000, 1),
      ok: d["ok"],
      copy: d["copy"],
      events: d["events"],
      replayed: d["replayed"],
      problems: d["problems"] || []
    }
  end

  defp blob_report do
    case :persistent_term.get({__MODULE__, :blob_mirror}, nil) do
      nil -> nil
      b -> %{b | at: iso(b.at)}
    end
  end

  # never-done counts as stale once the store has been up longer than the limit
  defp stale?(_at, nil, _started, _now), do: false
  defp stale?(nil, limit, started, now), do: now - started > limit
  defp stale?(at, limit, _started, now), do: now - at > limit

  @doc "Longest gap between consecutive scheduled UTC hours, in ms (`nil` when off)."
  def schedule_ms([]), do: nil
  def schedule_ms(nil), do: nil

  def schedule_ms(hours) do
    hs = hours |> Enum.uniq() |> Enum.sort()
    gaps = Enum.zip(hs, tl(hs) ++ [hd(hs) + 24]) |> Enum.map(fn {a, b} -> b - a end)
    Enum.max(gaps) * 3_600_000
  end

  # newest file in dir, cached for 60 s
  defp scan(store, what, dir, now) do
    case get(store, {:scan, what}) do
      {t, v} when now - t < @scan_ms ->
        v

      _ ->
        v = newest(dir)
        put(store, {:scan, what}, {now, v})
        v
    end
  end

  defp newest(dir) do
    with {:ok, names} <- File.ls(dir) do
      names
      |> Enum.reject(&(String.contains?(&1, ".tmp") or String.starts_with?(&1, ".")))
      |> Enum.flat_map(fn n ->
        p = Path.join(dir, n)

        case File.stat(p, time: :posix) do
          {:ok, %{type: :regular, mtime: m, size: s}} -> [%{at: m * 1000, file: p, bytes: s}]
          _ -> []
        end
      end)
      |> Enum.max_by(& &1.at, fn -> nil end)
    else
      _ -> nil
    end
  end

  defp iso(nil), do: nil
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end
