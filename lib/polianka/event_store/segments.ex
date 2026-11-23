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
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.{Sql, Reader}

  @max_rows 20_000

  @doc false
  def start(%{disk: :low} = st), do: reply_waiters(st, {:error, :disk_low})

  def start(st) do
    sql = "SELECT #{Enum.join(Sql.event_cols(), ", ")} FROM events WHERE rowid > ?1 ORDER BY rowid LIMIT ?2"

    # The select (up to 20k rows with payloads) runs in the task on the read pool, so
    # the writer never holds its connection for it. Rows above `last` are committed and
    # immutable, so a pool snapshot is as good as the writer's view.
    {name, last, dir} = {st.name, st.seg.last, st.segments_dir}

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
    require Logger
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
  def write(dir, rows) do
    File.mkdir_p!(dir)
    cols = Sql.event_cols()
    first = hd(hd(rows))
    last = hd(List.last(rows))
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M")
    file = Path.join(dir, "#{stamp}-#{first}-#{last}.jsonl.zst")

    body =
      Enum.map(rows, fn r ->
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

    case Polianka.EventStore.Fsync.write_atomic(file, EventStore.zstd(body), verify) do
      :ok -> {:ok, last, file}
      e -> e
    end
  end

  @doc "Segment files in `dir`, ordered by first rowid."
  def files(dir) do
    dir
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".jsonl.zst"))
    |> Enum.sort_by(fn f -> f |> String.split("-") |> Enum.at(1) |> String.to_integer() end)
    |> Enum.map(&Path.join(dir, &1))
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
