defmodule Polianka.EventStore.Backup do
  @moduledoc """
  Online snapshot into `backups/core-<yyyymmddHHMM>[-manual].db.zst` (zstd, about 3-4x smaller than the
  raw db), kept by age (`keep/2`): the newest 2 scheduled copies, one per day for 7 days, one per week
  for 4 weeks. A copy made by "Backup now" carries the `-manual` tag and is kept 24 h unless it is also
  the day's newest, so repeated clicks do not push out older days. Copies are fast-restore points: the
  restore of record is the segment set (`Polianka.EventStore.Segments`), replayed after the copy's max rowid.

  exqlite 0.43 does not expose `sqlite3_backup_*` (no NIF for it; only
  serialize/deserialize, which copy the whole database into memory in one call and
  would block the writer just like `VACUUM INTO`). The alternative chosen here is a
  logical, incremental online copy on the writer's own connection:

  1. `ATTACH` a temp file as `bk` (journal off, it is discarded on failure), create the
     schema there, note the current max rowids.
  2. Copy `events`, then `entities`, in rowid ranges of #{2_000} rows per step. Each
     step is one short statement; between steps the writer goes back to its mailbox
     (`{:backup_step, ref}` message), so appends interleave and wait at most one step.
  3. Final step, in one transaction: events appended since the start, entities
     changed since the start (`updated_ms`), and the small tables (checkpoints, blobs,
     meta, lease) in full; the main event count is read in the same transaction.
  4. `DETACH`; a task fsyncs the file, reopens it read-only and checks
     `PRAGMA quick_check` = ok and the event count. Only then is it compressed (64 MB zstd frames),
     the compressed file decompressed and compared by sha256 with the raw one, and renamed into place
     (and the directory fsynced); the raw temp file is removed. A failed nightly backup retries with backoff; a
     manual one (`backup_now/1`) returns the error. Skipped while the disk is low.

  Events are append-only, so the event part is exact as of the final step. Entity
  deletions made during the copy can survive in the snapshot; entities are a
  projection cache rebuilt from events, so this is accepted. Restore of record is
  the segment replay (`Polianka.EventStore.Segments.restore/3`).
  """
  alias Polianka.Persist.Raw

  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.{Fsync, Sql}

  @rows 2_000
  @chunk 64 * 1_048_576
  @max_manual 5
  @max_bytes 4_500_000_000
  @max_retries 6

  @doc false
  def start(%{disk: %{mode: :low}} = st, from) do
    Logger.warning("event store backup skipped: disk low")
    if from, do: GenServer.reply(from, {:error, :disk_low})
    st
  end

  def start(st, from) do
    File.mkdir_p!(st.backups.dir)
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M")
    tag = if from, do: "-manual", else: ""
    final = Path.join(st.backups.dir, "core-#{stamp}#{tag}.db.zst")
    tmp = Path.join(st.backups.dir, "core-#{stamp}#{tag}.db.tmp")
    File.rm(tmp)
    ref = make_ref()

    with :ok <- attach(st.db, tmp),
         {:ok, max_ev} <- Sql.one(st.db, "SELECT coalesce(max(rowid), 0) FROM main.events"),
         {:ok, max_ent} <- Sql.one(st.db, "SELECT coalesce(max(rowid), 0) FROM main.entities") do
      send(self(), {:backup_step, ref})
      b = %{ref: ref, from: from, tmp: tmp, final: final, phase: :events, last: 0, max: max_ev}
      %{st | backup: Map.merge(b, %{max_ev: max_ev, max_ent: max_ent, t0: EventStore.now_ms(), steps: 0})}
    else
      e -> fail(st, %{from: from, tmp: tmp}, e)
    end
  end

  defp attach(db, tmp) do
    with :ok <- Sqlite3.execute(db, "ATTACH DATABASE '#{String.replace(tmp, "'", "''")}' AS bk"),
         :ok <- Sqlite3.execute(db, "PRAGMA bk.journal_mode=OFF"),
         :ok <- Sqlite3.execute(db, "PRAGMA bk.synchronous=OFF") do
      # enc is added by ALTER in main, so it is the last column in both (SELECT * copies line up)
      Enum.reduce_while(Sql.schema("bk") ++ ["ALTER TABLE bk.events ADD COLUMN enc TEXT"], :ok, fn q, :ok ->
        step_ok(Sqlite3.execute(db, q))
      end)
    end
  end

  defp step_ok(:ok), do: {:cont, :ok}
  defp step_ok(e), do: {:halt, e}

  @doc false
  def step(%{backup: b} = st) do
    case b.phase do
      phase when phase in [:events, :entities] ->
        table = Atom.to_string(phase)

        if b.last >= b.max do
          next(st, phase)
        else
          hi = min(b.last + @rows, b.max)

          case run(st.db, "INSERT INTO bk.#{table} SELECT * FROM main.#{table} WHERE rowid > ?1 AND rowid <= ?2", [
                 b.last,
                 hi
               ]) do
            :ok ->
              send(self(), {:backup_step, b.ref})
              %{st | backup: %{b | last: hi, steps: b.steps + 1}}

            e ->
              fail(st, b, e)
          end
        end

      :final ->
        final(st, b)
    end
  end

  defp next(%{backup: b} = st, :events) do
    send(self(), {:backup_step, b.ref})
    %{st | backup: %{b | phase: :entities, last: 0, max: b.max_ent}}
  end

  defp next(%{backup: b} = st, :entities) do
    send(self(), {:backup_step, b.ref})
    %{st | backup: %{b | phase: :final}}
  end

  defp final(st, b) do
    stmts = [
      {"INSERT INTO bk.events SELECT * FROM main.events WHERE rowid > ?1", [b.max_ev]},
      {"INSERT OR REPLACE INTO bk.entities SELECT * FROM main.entities WHERE rowid > ?1 OR updated_ms >= ?2",
       [b.max_ent, b.t0]},
      {"INSERT INTO bk.checkpoints SELECT * FROM main.checkpoints", []},
      {"INSERT INTO bk.blobs SELECT * FROM main.blobs", []},
      {"INSERT INTO bk.meta SELECT * FROM main.meta", []},
      {"INSERT INTO bk.lease SELECT * FROM main.lease", []},
      {"INSERT INTO bk.records SELECT * FROM main.records", []},
      {"INSERT INTO bk.records_seq SELECT * FROM main.records_seq", []},
      {"INSERT INTO bk.record_cursors SELECT * FROM main.record_cursors", []}
    ]

    # The event count the snapshot must hold, read inside the same transaction.
    res =
      with :ok <- Sqlite3.execute(st.db, "BEGIN IMMEDIATE") do
        r = Enum.reduce_while(stmts, :ok, fn {q, p}, :ok -> step_ok(run(st.db, q, p)) end)

        with :ok <- r,
             {:ok, n} <- copy_counts(st.db),
             :ok <- Sqlite3.execute(st.db, "COMMIT") do
          {:ok, n}
        else
          e ->
            Sqlite3.execute(st.db, "ROLLBACK")
            e
        end
      end

    with {:ok, n} <- res, :ok <- Sqlite3.execute(st.db, "DETACH DATABASE bk") do
      %{st | backup: Map.merge(b, %{phase: :verify, task: verify_task(b, n), events: n})}
    else
      e -> fail(st, b, e)
    end
  end

  # Integrity check off the writer: fsync, reopen read-only, quick_check, count. The edge_state.db copy
  # (a VACUUM INTO inside Persist.Db, which can take seconds) runs here too: never on the writer.
  defp verify_task(b, n) do
    Task.async(fn ->
      with :ok <- verify(b.tmp, n), :ok <- compress(b.tmp, b.final) do
        edge_state_copy(b.final)
      end
    end)
  end

  # compaction may delete rows the copy already holds: the copy then has more events than main,
  # never fewer, and that is the count the verification must find in the file
  defp copy_counts(db) do
    with {:ok, main_n} <- Sql.one(db, "SELECT count(*) FROM main.events"),
         {:ok, n} <- Sql.one(db, "SELECT count(*) FROM bk.events"),
         {:ok, main_max} <- Sql.one(db, "SELECT coalesce(max(rowid), 0) FROM main.events"),
         {:ok, max} <- Sql.one(db, "SELECT coalesce(max(rowid), 0) FROM bk.events"),
         :ok <- copy_complete(n, main_n, max, main_max) do
      {:ok, n}
    end
  end

  @doc """
  Compress the raw snapshot `src` into `dst` (zstd frames of 64 MB, concatenated), write it atomically and
  check it by decompressing the temp file and comparing the sha256 with the raw file.
  """
  def compress(src, dst) do
    raw = File.read!(src)
    want = :crypto.hash(:sha256, raw)
    body = for <<c::binary-size(@chunk) <- raw>>, do: EventStore.zstd(c)
    rest = byte_size(raw) - div(byte_size(raw), @chunk) * @chunk
    last = binary_part(raw, byte_size(raw) - rest, rest)
    tail = if rest > 0, do: [EventStore.zstd(last)], else: []
    check = fn tmp -> if sha(tmp) == {:ok, want}, do: :ok, else: {:error, :compressed_mismatch} end
    empty = if raw == "", do: [EventStore.zstd("")], else: []
    Raw.write_atomic(:eventlog, dst, body ++ tail ++ empty, check)
  end

  defp sha(zst) do
    {:ok, :crypto.hash(:sha256, zst |> File.read!() |> EventStore.unzstd())}
  rescue
    e -> {:error, e}
  end

  @doc """
  Full check of a stored copy: decompress it and check the SQLite header. `{:ok, raw_bytes}` or `{:error, why}`.
  Used by the restore drill; a truncated or flipped file fails here.
  """
  def verify_copy(file) do
    raw = file |> File.read!() |> EventStore.unzstd()

    case raw do
      <<"SQLite format 3", 0, _::binary>> -> {:ok, byte_size(raw)}
      _ -> {:error, :not_sqlite}
    end
  rescue
    e -> {:error, {:corrupt, Exception.message(e)}}
  end

  @doc "Decompress a `.db.zst` copy to `dest` (a plain db file)."
  def extract(file, dest) do
    with {:ok, bin} <- File.read(file),
         {:ok, raw} <- safe_unzstd(bin),
         do: Raw.write(:eventlog, dest, raw)
  end

  defp safe_unzstd(bin) do
    {:ok, EventStore.unzstd(bin)}
  rescue
    e -> {:error, {:corrupt, Exception.message(e)}}
  end

  @doc """
  Check a finished snapshot file: fsynced, `PRAGMA quick_check` = ok, `n` events. A `.zst` copy is
  extracted to a temp file next to it first.
  """
  def verify(file, n) do
    if String.ends_with?(file, ".zst") do
      tmp = file <> ".verify#{System.unique_integer([:positive])}"

      try do
        with :ok <- extract(file, tmp), do: verify_db(tmp, n)
      after
        File.rm(tmp)
      end
    else
      verify_db(file, n)
    end
  end

  defp verify_db(file, n) do
    with :ok <- Fsync.sync_file(file),
         {:ok, db} <- Sqlite3.open(file, mode: :readonly) do
      try do
        with {:ok, "ok"} <- Sql.one(db, "PRAGMA quick_check"),
             {:ok, ^n} <- Sql.one(db, "SELECT count(*) FROM events") do
          :ok
        else
          {:ok, got} -> {:error, {:verify_failed, got, n}}
          e -> e
        end
      after
        Sqlite3.close(db)
      end
    end
  end

  @doc false
  # Result of the verify task (from EventStore.handle_info).
  def verified(%{backup: b} = st, :ok) do
    File.rm(b.tmp)

    case File.stat(b.final) do
      {:ok, %{size: bytes}} ->
        finish(st, b, bytes)

      e ->
        fail(st, b, e)
    end
  end

  def verified(%{backup: b} = st, e), do: fail(st, b, e)

  # edge_state.db (Persist) rides along with every core.db snapshot as `<backups dir>/edge_state.db` (overwritten).
  # Runs in the verify task (one backup at a time, so never two copies to the same file). A failed copy does not
  # fail the core backup, but it is logged.
  defp edge_state_copy(final) do
    case Polianka.Persist.Db.snapshot(Path.join(Path.dirname(final), "edge_state.db")) do
      :ok -> :ok
      e -> Logger.warning("event store backup: edge_state.db copy failed: #{inspect(e)}")
    end

    :ok
  catch
    kind, exit_reason ->
      Logger.warning("event store backup: edge_state.db copy failed: #{inspect({kind, exit_reason})}")
      :ok
  end

  defp finish(st, b, bytes) do
    ms = EventStore.now_ms() - b.t0
    prune(Path.dirname(b.final))
    tag = if b.from, do: "manual"
    info = %{file: b.final, bytes: bytes, ms: ms, steps: b.steps + 1, events: b.events, verified: true, tag: tag}
    Sql.run(st.db, st.stmts.meta, ["last_backup", JSON.encode!(info)])
    Polianka.BackupStatus.snapshot(st.name, b.final, bytes)
    Logger.info("event store backup #{b.final}: #{bytes} bytes, #{b.events} events in #{ms} ms (verified)")
    if b.from, do: GenServer.reply(b.from, {:ok, info})
    %{st | backup: nil, backups: %{st.backups | retry: 0}}
  end

  @doc false
  # at least as many events and a last row at least as new as main's: a copy with a stale tail fails even when
  # its count happens to reach main's
  def copy_complete(n, main_n, max \\ nil, main_max \\ nil)
  def copy_complete(n, main_n, _max, _main_max) when n < main_n, do: {:error, {:copy_incomplete, n, main_n}}

  def copy_complete(n, main_n, max, main_max) when is_integer(max) and is_integer(main_max) and max < main_max,
    do: {:error, {:copy_incomplete, n, main_n, max, main_max}}

  def copy_complete(_n, _main_n, _max, _main_max), do: :ok

  defp fail(st, b, e) do
    Logger.error("event store backup failed: #{inspect(e)}")
    if b[:phase] != :verify, do: Sqlite3.execute(st.db, "DETACH DATABASE bk")
    File.rm(b.tmp)

    # A manual backup reports the error; a nightly one retries with backoff
    # (1, 2, 4 ... min, capped at 1 h, at most 6 tries per night).
    if b[:from] do
      GenServer.reply(b.from, {:error, e})
      %{st | backup: nil}
    else
      n = st.backups.retry + 1

      if n <= @max_retries,
        do: Process.send_after(self(), :backup_retry, min(60_000 * Integer.pow(2, n - 1), 3_600_000))

      %{st | backup: nil, backups: %{st.backups | retry: n}}
    end
  end

  defp run(db, sql, params) do
    case Sql.all(db, sql, params) do
      {:ok, _} -> :ok
      e -> e
    end
  end

  @name ~r/^core-(\d{12})(-manual)?\.db(\.zst)?$/

  @doc "Parse a copy name: `%{stamp: NaiveDateTime, manual: bool, zst: bool, file: name}` or nil."
  def parse(name) do
    with [_, st, man, zst] <- Regex.run(@name, name, capture: :all) |> pad(),
         <<y::binary-4, mo::binary-2, d::binary-2, h::binary-2, mi::binary-2>> <- st,
         {:ok, ndt} <-
           NaiveDateTime.new(
             String.to_integer(y),
             String.to_integer(mo),
             String.to_integer(d),
             String.to_integer(h),
             String.to_integer(mi),
             0
           ) do
      %{file: name, stamp: ndt, manual: man == "-manual", zst: zst == ".zst"}
    else
      _ -> nil
    end
  end

  defp pad(nil), do: nil
  defp pad(l), do: l ++ List.duplicate("", 4 - length(l))

  @doc "Copies in `dir` (parsed names), newest first."
  def copies(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        names |> Enum.map(&parse/1) |> Enum.reject(&is_nil/1) |> Enum.sort_by(& &1.stamp, {:desc, NaiveDateTime})

      _ ->
        []
    end
  end

  @doc """
  The copies to keep (a subset of `copies`, from `copies/1`; the caller drops corrupt ones first):
  the newest 2 scheduled copies, the newest copy of each of the last 7 days, the newest of each of the
  4 weeks before that, and manual copies younger than 24 h (at most #{@max_manual}).
  """
  def keep(copies, now \\ NaiveDateTime.utc_now()) do
    sorted = Enum.sort_by(copies, & &1.stamp, {:desc, NaiveDateTime})
    today = NaiveDateTime.to_date(now)
    age = fn c -> Date.diff(today, NaiveDateTime.to_date(c.stamp)) end

    newest2 = sorted |> Enum.reject(& &1.manual) |> Enum.take(2)
    days = sorted |> Enum.filter(&(age.(&1) in 0..6)) |> Enum.uniq_by(&NaiveDateTime.to_date(&1.stamp))
    weeks = sorted |> Enum.filter(&(age.(&1) in 7..34)) |> Enum.uniq_by(&div(age.(&1), 7))
    manual = recent_manual(sorted, now)

    MapSet.new(newest2 ++ days ++ weeks ++ manual, & &1.file)
  end

  # drop the oldest kept copies until the rest fits `max_bytes`; the newest 2 scheduled copies stay
  defp cap(keep, good, dir, max_bytes) do
    size = fn c ->
      case File.stat(Path.join(dir, c.file)) do
        {:ok, %{size: n}} -> n
        _ -> 0
      end
    end

    kept = Enum.filter(good, &(&1.file in keep))

    pinned =
      good
      |> Enum.reject(& &1.manual)
      |> Enum.sort_by(& &1.stamp, {:desc, NaiveDateTime})
      |> Enum.take(2)
      |> MapSet.new(& &1.file)

    droppable = kept |> Enum.reject(&(&1.file in pinned)) |> Enum.sort_by(& &1.stamp, {:asc, NaiveDateTime})
    over = kept |> Enum.map(size) |> Enum.sum() |> Kernel.-(max_bytes)

    {drop, _} =
      Enum.reduce_while(droppable, {[], over}, fn c, {acc, over} ->
        if over <= 0, do: {:halt, {acc, over}}, else: {:cont, {[c.file | acc], over - size.(c)}}
      end)

    MapSet.difference(keep, MapSet.new(drop))
  end

  defp recent_manual(sorted, now) do
    sorted
    |> Enum.filter(&(&1.manual and NaiveDateTime.diff(now, &1.stamp) < 86_400))
    |> Enum.take(@max_manual)
  end

  @doc """
  Apply the keep policy to `dir`: a copy whose header does not read (`valid`, default a zstd frame header
  check) is moved aside to `<name>.corrupt` and does not count; the rest outside `keep/2` is removed.
  The kept copies are also held under `max_bytes` (default #{@max_bytes}, so the backup directory stays
  under 5 GB with the segments beside it): the oldest kept copy goes first, the newest 2 scheduled never.
  Returns `%{kept: [name], removed: [name], corrupt: [name]}`.
  """
  def prune(dir, now \\ NaiveDateTime.utc_now(), valid \\ &header_ok?/1, max_bytes \\ @max_bytes) do
    all = copies(dir)
    {good, bad} = Enum.split_with(all, &valid.(Path.join(dir, &1.file)))

    Enum.each(
      bad,
      &Raw.rename(:eventlog, Path.join(dir, &1.file), Path.join(dir, &1.file <> ".corrupt"))
    )

    keep = good |> keep(now) |> cap(good, dir, max_bytes)
    drop = for c <- good, c.file not in keep, do: c.file
    Enum.each(drop, &File.rm(Path.join(dir, &1)))
    %{kept: Enum.sort(keep), removed: Enum.sort(drop), corrupt: Enum.map(bad, & &1.file)}
  end

  @doc "Cheap check: a `.zst` file starts with a readable zstd frame, a plain `.db` with the SQLite header."
  def header_ok?(path) do
    case File.open(path, [:read, :binary], &IO.binread(&1, 64)) do
      {:ok, <<"SQLite format 3", 0, _::binary>>} ->
        not String.ends_with?(path, ".zst")

      {:ok, bin} when is_binary(bin) and byte_size(bin) > 8 ->
        String.ends_with?(path, ".zst") and match?({:ok, _}, safe_header(bin))

      _ ->
        false
    end
  end

  defp safe_header(bin) do
    :zstd.get_frame_header(bin)
  catch
    _, _ -> :error
  end
end
