defmodule Polianka.EventStore.Segments do
  @moduledoc """
  Primary backup (§6.3): every minute the writer selects events with rowid above the
  last exported one (up to #{20_000} rows per segment) and hands them to a task,
  which writes `segments/<yyyymmddHHMM>-<firstrowid>-<lastrowid>.jsonl.zst`
  (zstd from OTP's `:zstd`, one JSON object per line with every column, payload as
  stored) to a temp file, fsyncs it, re-reads and checks it (row count, first and
  last rowid), renames it and fsyncs the directory (`Polianka.EventStore.Fsync`).
  Only after all of that does the writer advance `meta.segment_last_rowid`. A failed
  write is retried after 5 s, 10 s, 20 s ... (capped at the minute tick). Export is
  skipped while the disk is below 1 % (`:low`), so a full disk is not made worse.

  `restore/3` replays segments into an empty store, keeping rowid, id and seq.

  File kinds (all `.jsonl.zst`, same line format):

    * minute: `<yyyymmddHHMM>-<first>-<last>`
    * base: `base-<first>-<last>`, a one-time export of the events older than the first
      minute file (`export_base/3`, `mix polianka.segments.base`), cut in files of 20k rows
    * day: `day-<yyyymmdd>-<first>-<last>`, a closed UTC day's minute files merged by
      `compact_days/2` (verified by row count and first/last rowid before the minute files go)
  """
  alias Polianka.EventStore
  alias Polianka.Persist.Raw
  require Logger
  alias Polianka.EventStore.{Fsync, Reader, Sql}

  @max_rows 20_000

  @doc false
  def start(%{disk: %{mode: :low}} = st), do: reply_waiters(st, {:error, :disk_low})

  def start(st) do
    sql = "SELECT #{Enum.join(Sql.event_cols(), ", ")} FROM events WHERE rowid > ?1 ORDER BY rowid LIMIT ?2"

    # The select (up to 20k rows with payloads) runs in the task on the read pool, so
    # the writer never holds its connection for it. Rows above `last` are committed and
    # immutable, so a pool snapshot is as good as the writer's view.
    {name, last, dir} = {st.name, st.seg.last, st.seg.dir}

    task =
      Task.async(fn ->
        case EventStore.pool_read(name, sql, [last, @max_rows], 30_000) do
          {:ok, []} -> :empty
          {:ok, rows} -> write(dir, rows)
          {:error, e} -> {:error, e}
        end
      end)

    put_in(st.seg.task, task)
  end

  @doc false
  def done(st, {:ok, last, file}) do
    meta = st.stmts.meta

    case Sql.run(st.db, meta, ["segment_last_rowid", Integer.to_string(last)]) do
      :ok ->
        Polianka.BackupStatus.segment(st.name, file)
        st = %{st | seg: st.seg |> Map.merge(%{last: last, task: nil, retries: 0})}
        # More rows than one segment holds: continue at once.
        start(st)

      e ->
        reply_waiters(%{st | seg: %{st.seg | task: nil}}, e)
    end
  end

  def done(st, :empty) do
    Polianka.BackupStatus.segment(st.name, nil)
    reply_waiters(%{st | seg: %{st.seg | task: nil}}, {:ok, st.seg.last})
  end

  def done(st, other) do
    n = Map.get(st.seg, :retries, 0)
    delay = min(5_000 * Integer.pow(2, min(n, 10)), 60_000)
    Logger.error("segment export failed (retry #{n + 1} in #{delay} ms): #{inspect(other)}")
    Process.send_after(self(), :segment_retry, delay)
    reply_waiters(%{st | seg: st.seg |> Map.merge(%{task: nil, retries: n + 1})}, {:error, other})
  end

  defp reply_waiters(st, reply) do
    Enum.each(st.seg.waiters, &GenServer.reply(&1, reply))
    %{st | seg: %{st.seg | waiters: []}}
  end

  @doc false
  def write(dir, rows, name_fun \\ nil) do
    File.mkdir_p!(dir)
    cols = Sql.event_cols()
    first = hd(hd(rows))
    last = hd(List.last(rows))
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M")
    file = Path.join(dir, if(name_fun, do: name_fun.(first, last), else: "#{stamp}-#{first}-#{last}.jsonl.zst"))

    body =
      Enum.map(rows, fn r ->
        r = List.update_at(r, 13, &Polianka.EventStore.Reader.payload/1)
        [JSON.encode!(Map.new(Enum.zip(cols, r))), ?\n]
      end)

    n = length(rows)

    verify = fn tmp ->
      case read_file(tmp) do
        evs when length(evs) == n ->
          if hd(evs)["rowid"] == first and List.last(evs)["rowid"] == last,
            do: :ok,
            else: {:error, :segment_verify_rowids}

        evs ->
          {:error, {:segment_verify_count, length(evs), n}}
      end
    end

    case Raw.write_atomic(:eventlog, file, EventStore.zstd(body), verify) do
      :ok -> {:ok, last, file}
      e -> e
    end
  end

  @minute ~r/^(\d{12})-(\d+)-(\d+)\.jsonl\.zst$/
  @base ~r/^base-(\d+)-(\d+)\.jsonl\.zst$/
  @day ~r/^day-(\d{8})-(\d+)-(\d+)\.jsonl\.zst$/

  @doc """
  Parse a segment file name into `%{kind: :minute | :base | :day, first: n, last: n, date: "yyyymmdd" | nil, path: name}`
  (`nil` for any other name, temp files included).
  """
  def parse(name) do
    b = Path.basename(name)

    cond do
      m = Regex.run(@minute, b) -> info(:minute, String.slice(Enum.at(m, 1), 0, 8), m, 2, name)
      m = Regex.run(@base, b) -> info(:base, nil, m, 1, name)
      m = Regex.run(@day, b) -> info(:day, Enum.at(m, 1), m, 2, name)
      true -> nil
    end
  end

  defp info(kind, date, m, i, name),
    do: %{
      kind: kind,
      date: date,
      first: String.to_integer(Enum.at(m, i)),
      last: String.to_integer(Enum.at(m, i + 1)),
      path: Path.basename(name)
    }

  @doc "Segment files in `dir`, ordered by first rowid (a larger file first when ranges start together)."
  def files(dir) do
    {:ok, names} = Polianka.Fs.ls(dir)

    names
    |> Enum.map(&parse/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(&{&1.first, -&1.last})
    |> Enum.map(&Path.join(dir, &1.path))
  end

  @doc "Parsed infos of the segment files in `dir` (see `parse/1`), ordered like `files/1`."
  def infos(dir), do: dir |> files() |> Enum.map(&parse/1)

  @base_rows 20_000

  @doc """
  One-time export of the events older than the first minute/day file into `base-<first>-<last>.jsonl.zst`
  files of #{@base_rows} rows (the record has no gap below the first minute segment). Resumes after the
  newest existing base file. `read` is `fn sql, params -> {:ok, rows} | {:error, e} end`, so a script can
  read a core.db read-only without starting the store. Options: `:upto` (last rowid to export, default one
  below the first non-base file), `:rows` (rows per file). Returns `{:ok, %{files: n, rows: n, upto: n}}`.
  """
  def export_base(read, dir, opts \\ []) do
    infos = if File.dir?(dir), do: infos(dir), else: []
    base_last = infos |> Enum.filter(&(&1.kind == :base)) |> Enum.map(& &1.last) |> Enum.max(fn -> 0 end)
    first_seg = infos |> Enum.reject(&(&1.kind == :base)) |> Enum.map(& &1.first) |> Enum.min(fn -> nil end)
    upto = opts[:upto] || (first_seg && first_seg - 1)

    cond do
      upto == nil ->
        {:error, :no_segments}

      upto <= base_last ->
        {:ok, %{files: 0, rows: 0, upto: base_last}}

      true ->
        start = %{files: 0, rows: 0, upto: base_last}
        export_base_loop(read, dir, base_last, upto, opts[:rows] || @base_rows, start)
    end
  end

  defp export_base_loop(_read, _dir, last, upto, _n, acc) when last >= upto, do: {:ok, acc}

  defp export_base_loop(read, dir, last, upto, n, acc) do
    sql =
      "SELECT #{Enum.join(Sql.event_cols(), ", ")} FROM events WHERE rowid > ?1 AND rowid <= ?2 ORDER BY rowid LIMIT ?3"

    case read.(sql, [last, upto, n]) do
      {:ok, []} ->
        {:ok, %{acc | upto: upto}}

      {:ok, rows} ->
        case write(dir, rows, fn f, l -> "base-#{pad(f)}-#{pad(l)}.jsonl.zst" end) do
          {:ok, new_last, _file} ->
            export_base_loop(read, dir, new_last, upto, n, %{
              files: acc.files + 1,
              rows: acc.rows + length(rows),
              upto: new_last
            })

          e ->
            e
        end

      {:error, e} ->
        {:error, e}
    end
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(9, "0")

  @doc """
  Check the segment set in `dir` against the events table behind `read`: for each file the rows in its
  rowid range must equal the file's row count, and no row at or below the highest covered rowid may lie
  outside every file. Returns `%{ok: bool, files: n, rows: n, uncovered: n, mismatched: [file]}`.
  """
  def verify_coverage(read, dir) do
    infos = infos(dir)

    {mismatched, rows} =
      Enum.reduce(infos, {[], 0}, fn i, {bad, rows} ->
        n = length(read_file(Path.join(dir, i.path)))
        {:ok, [[c]]} = read.("SELECT count(*) FROM events WHERE rowid BETWEEN ?1 AND ?2", [i.first, i.last])
        {if(c == n, do: bad, else: [i.path | bad]), rows + n}
      end)

    top = infos |> Enum.map(& &1.last) |> Enum.max(fn -> 0 end)
    {:ok, [[below]]} = read.("SELECT count(*) FROM events WHERE rowid <= ?1", [top])
    # overlapping files (a day file beside leftover minute files) are counted once by rowid
    covered = covered_rows(dir, infos)
    uncovered = below - covered

    %{
      ok: mismatched == [] and uncovered == 0,
      files: length(infos),
      rows: rows,
      uncovered: uncovered,
      mismatched: Enum.reverse(mismatched)
    }
  end

  defp covered_rows(dir, infos) do
    infos
    |> Enum.flat_map(fn i -> dir |> Path.join(i.path) |> read_file() |> Enum.map(& &1["rowid"]) end)
    |> MapSet.new()
    |> MapSet.size()
  end

  @doc """
  Merge the minute files of every closed UTC day (before `:today`, default today) into one day file.
  The merged file is written atomically and verified (row count = distinct rows of the inputs, first and
  last rowid) before any minute file is removed, so an interrupted run leaves the minute files (and at
  worst a day file beside them, which restore reads without duplicates). With `apply: false` nothing is
  written or deleted and the plan is returned. Returns `{:ok, [%{date:, files: n, rows: n, applied: bool}]}`.
  """
  def compact_days(dir, opts \\ []) do
    today = opts[:today] || Date.utc_today()
    cutoff = Calendar.strftime(today, "%Y%m%d")
    apply? = Keyword.get(opts, :apply, true)
    infos = if File.dir?(dir), do: infos(dir), else: []
    days = infos |> Enum.filter(&(&1.kind == :day)) |> Map.new(&{&1.date, &1})

    plan =
      infos
      |> Enum.filter(&(&1.kind == :minute and &1.date < cutoff))
      |> Enum.group_by(& &1.date)
      |> Enum.sort()

    {:ok, Enum.map(plan, fn {date, mins} -> compact_day(dir, date, mins, days[date], apply?, opts) end)}
  end

  defp compact_day(dir, date, mins, existing, apply?, opts) do
    res = %{date: date, files: length(mins), rows: nil, applied: false}

    if apply? do
      with {:ok, rows, day} <- merged_day(dir, date, mins, existing),
           :ok <- check_hook(opts, :before_delete) do
        Enum.each(mins, &File.rm(Path.join(dir, &1.path)))
        Fsync.sync_dir(dir)
        %{res | rows: rows, applied: day != nil}
      else
        _ -> res
      end
    else
      Logger.info("segment compaction (dry run): would merge #{length(mins)} files of #{date}")
      res
    end
  end

  defp check_hook(opts, at), do: if(opts[:crash_at] == at, do: {:error, :interrupted}, else: :ok)

  # a verified day file covering the minute files (an earlier run was cut before deleting them), or a new one
  defp merged_day(dir, date, mins, existing) do
    rows =
      mins
      |> Enum.flat_map(&read_file(Path.join(dir, &1.path)))
      |> Enum.uniq_by(& &1["rowid"])
      |> Enum.sort_by(& &1["rowid"])

    ids = MapSet.new(rows, & &1["rowid"])

    if existing && day_covers?(dir, existing, ids) do
      {:ok, MapSet.size(ids), existing}
    else
      write_day(dir, date, rows)
    end
  end

  defp write_day(dir, date, rows) do
    first = hd(rows)["rowid"]
    last = List.last(rows)["rowid"]
    file = Path.join(dir, "day-#{date}-#{first}-#{last}.jsonl.zst")
    n = length(rows)
    body = Enum.map(rows, &[JSON.encode!(&1), ?\n])

    case Raw.write_atomic(:eventlog, file, EventStore.zstd(body), &verify_day(&1, n, first, last)) do
      :ok -> {:ok, n, %{path: Path.basename(file)}}
      e -> e
    end
  end

  defp verify_day(tmp, n, first, last) do
    case read_file(tmp) do
      evs when length(evs) != n -> {:error, {:day_verify_count, length(evs), n}}
      evs -> if span(evs) == {first, last}, do: :ok, else: {:error, :day_verify_rowids}
    end
  end

  defp span(evs), do: {hd(evs)["rowid"], List.last(evs)["rowid"]}

  defp day_covers?(dir, day, ids) do
    have = dir |> Path.join(day.path) |> read_file() |> MapSet.new(& &1["rowid"])
    MapSet.subset?(ids, have)
  rescue
    _e -> false
  end

  @doc "Decode one segment file into raw event maps (rowid, seq, v and payload kept)."
  def read_file(file) do
    file
    |> File.read!()
    |> EventStore.unzstd()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  @doc """
  Replay every segment of `dir` into `store` (empty or a prefix of the same log; ids
  already present are skipped). Returns `{:ok, %{files: n, events: n}}`.
  """
  def restore(dir, store, batch \\ 500) do
    Enum.reduce_while(files(dir), {:ok, %{files: 0, events: 0}}, fn f, {:ok, acc} ->
      evs = read_file(f)

      res =
        evs
        |> Enum.chunk_every(batch)
        |> Enum.reduce_while(:ok, fn chunk, :ok ->
          case EventStore.append_raw(store, chunk, [], 120_000) do
            {:ok, _} -> {:cont, :ok}
            e -> {:halt, e}
          end
        end)

      case res do
        :ok -> {:cont, {:ok, %{files: acc.files + 1, events: acc.events + length(evs)}}}
        e -> {:halt, e}
      end
    end)
  end

  @doc "Per-topic last seq and total count, for restore verification."
  def summary(store) do
    {:ok, rows} = Reader.q(store, "SELECT topic, max(seq), count(*) FROM events GROUP BY topic", [], 120_000)
    %{count: Enum.sum(Enum.map(rows, &Enum.at(&1, 2))), last_seq: Map.new(rows, fn [t, s, _] -> {t, s} end)}
  end
end
