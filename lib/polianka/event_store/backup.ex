defmodule Polianka.EventStore.Backup do
  @moduledoc """
  Nightly online snapshot into `backups/core-<yyyymmddHHMM>.db` (keeps the newest 7).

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
     meta, lease) in full. Then `DETACH` and rename into place.

  Events are append-only, so the event part is exact as of the final step. Entity
  deletions made during the copy can survive in the snapshot; entities are a
  projection cache rebuilt from events, so this is accepted. Restore of record is
  the segment replay (`Polianka.EventStore.Segments.restore/3`).
  """
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.Sql

  @rows 2_000
  @keep 7

  @doc false
  def start(st, from) do
    File.mkdir_p!(st.backups_dir)
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M")
    final = Path.join(st.backups_dir, "core-#{stamp}.db")
    tmp = final <> ".tmp"
    File.rm(tmp)
    ref = make_ref()

    with :ok <- Sqlite3.execute(st.db, "ATTACH DATABASE '#{String.replace(tmp, "'", "''")}' AS bk"),
         :ok <- Sqlite3.execute(st.db, "PRAGMA bk.journal_mode=OFF"),
         :ok <- Sqlite3.execute(st.db, "PRAGMA bk.synchronous=OFF"),
         :ok <- Enum.reduce_while(Sql.schema("bk"), :ok, fn q, :ok -> step_ok(Sqlite3.execute(st.db, q)) end),
         {:ok, max_ev} <- Sql.one(st.db, "SELECT coalesce(max(rowid), 0) FROM main.events"),
         {:ok, max_ent} <- Sql.one(st.db, "SELECT coalesce(max(rowid), 0) FROM main.entities") do
      send(self(), {:backup_step, ref})

      %{
        st
        | backup: %{
            ref: ref,
            from: from,
            tmp: tmp,
            final: final,
            phase: :events,
            last: 0,
            max: max_ev,
            max_ev: max_ev,
            max_ent: max_ent,
            t0: EventStore.now_ms(),
            steps: 0
          }
      }
    else
      e -> fail(st, %{from: from, tmp: tmp}, e)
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

          case run(st.db, "INSERT INTO bk.#{table} SELECT * FROM main.#{table} WHERE rowid > ?1 AND rowid <= ?2", [b.last, hi]) do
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
      {"INSERT OR REPLACE INTO bk.entities SELECT * FROM main.entities WHERE rowid > ?1 OR updated_ms >= ?2", [b.max_ent, b.t0]},
      {"INSERT INTO bk.checkpoints SELECT * FROM main.checkpoints", []},
      {"INSERT INTO bk.blobs SELECT * FROM main.blobs", []},
      {"INSERT INTO bk.meta SELECT * FROM main.meta", []},
      {"INSERT INTO bk.lease SELECT * FROM main.lease", []}
    ]

    res =
      with :ok <- Sqlite3.execute(st.db, "BEGIN IMMEDIATE") do
        r = Enum.reduce_while(stmts, :ok, fn {q, p}, :ok -> step_ok(run(st.db, q, p)) end)

        with :ok <- r, :ok <- Sqlite3.execute(st.db, "COMMIT") do
          :ok
        else
          e -> Sqlite3.execute(st.db, "ROLLBACK"); e
        end
      end

    with :ok <- res, :ok <- Sqlite3.execute(st.db, "DETACH DATABASE bk"), :ok <- File.rename(b.tmp, b.final) do
      ms = EventStore.now_ms() - b.t0
      bytes = File.stat!(b.final).size
      prune(Path.dirname(b.final))
      info = %{file: b.final, bytes: bytes, ms: ms, steps: b.steps + 1}
      Sql.run(st.db, st.stmts.meta, ["last_backup", JSON.encode!(info)])
      Logger.info("event store backup #{b.final}: #{bytes} bytes in #{ms} ms, #{info.steps} steps")
      if b.from, do: GenServer.reply(b.from, {:ok, info})
      %{st | backup: nil}
    else
      e -> fail(st, b, e)
    end
  end

  defp fail(st, b, e) do
    Logger.error("event store backup failed: #{inspect(e)}")
    Sqlite3.execute(st.db, "DETACH DATABASE bk")
    File.rm(b.tmp)
    if b.from, do: GenServer.reply(b.from, {:error, e})
    %{st | backup: nil}
  end

  defp run(db, sql, params) do
    case Sql.all(db, sql, params) do
      {:ok, _} -> :ok
      e -> e
    end
  end

  defp prune(dir) do
    dir
    |> File.ls!()
    |> Enum.filter(&(String.starts_with?(&1, "core-") and String.ends_with?(&1, ".db")))
    |> Enum.sort(:desc)
    |> Enum.drop(@keep)
    |> Enum.each(&File.rm(Path.join(dir, &1)))
  end
end
