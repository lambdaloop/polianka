defmodule Polianka.EdgeStore do
  @moduledoc """
  edge.db (spec §6.2): the edge outbox of events not yet acked by core, plus a small kv table
  (policy snapshot, seen command idempotency keys, last ack). Opened by exactly one process,
  `Polianka.EdgeLink.Client`, with the same NFS rules as core.db (§6.3): exclusive locking set
  before WAL (no `-shm`), `synchronous=FULL`.

  Outbox seqs come from `AUTOINCREMENT`, so a seq is never reused even after its row is acked
  and deleted; core relies on per-edge seqs being contiguous and increasing.
  """
  alias Exqlite.Sqlite3
  alias Polianka.EventStore.Sql
  alias Polianka.Persist.Raw

  def open(path) do
    File.mkdir_p!(Path.dirname(path))
    {:ok, db} = Sqlite3.open(path)

    for s <- [
          "PRAGMA locking_mode=EXCLUSIVE",
          "PRAGMA journal_mode=WAL",
          "PRAGMA synchronous=FULL",
          "CREATE TABLE IF NOT EXISTS outbox (seq INTEGER PRIMARY KEY AUTOINCREMENT, sid TEXT NOT NULL, topic TEXT NOT NULL, id TEXT NOT NULL, delta INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL)",
          "CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT NOT NULL)",
          # durable tool_req frames (Polianka.Tools writes), deleted when core answers tool_res
          "CREATE TABLE IF NOT EXISTS tool_outbox (req_id TEXT PRIMARY KEY, body TEXT NOT NULL, at INTEGER NOT NULL)",
          # commands this edge started or finished, so a resent command is never applied twice
          "CREATE TABLE IF NOT EXISTS applied_cmds (id TEXT PRIMARY KEY, body TEXT NOT NULL, at INTEGER NOT NULL)"
        ],
        do: Sql.exec!(db, s)

    move_cmd_keys(db)
    incremental_vacuum(db)
    add_acked_at(db)
    check_schema_version!(db)
    # Force the exclusive lock now so a second opener fails fast instead of later.
    Sql.exec!(db, "BEGIN IMMEDIATE")
    Sql.exec!(db, "COMMIT")
    keep_seq_floor(db)
    db
  end

  # acked_at (ms): acked rows are kept for a retention window (review S9) so a core restored
  # from an older backup (welcome.ack below our ack) can be re-sent what it lost.
  defp add_acked_at(db) do
    {:ok, cols} = Sql.all(db, "PRAGMA table_info(outbox)")

    unless Enum.any?(cols, fn [_, n | _] -> n == "acked_at" end),
      do: Sql.exec!(db, "ALTER TABLE outbox ADD COLUMN acked_at INTEGER")
  end

  # A fresh file after a delete must not restart seqs below what core already acked.
  defp keep_seq_floor(db) do
    case kv_get(db, "acked") do
      nil ->
        :ok

      a ->
        {:ok, max} = Sql.one(db, "SELECT coalesce(max(seq), 0) FROM outbox")
        if max < a, do: Sql.exec!(db, "INSERT OR REPLACE INTO sqlite_sequence(name, seq) VALUES ('outbox', #{a})")
    end
  end

  @schema_version 1

  # `PRAGMA user_version` marks the file layout: 0 (never set) becomes 1; a file written by a newer
  # layout is refused instead of being read wrongly.
  defp check_schema_version!(db) do
    {:ok, v} = Sql.one(db, "PRAGMA user_version")

    cond do
      v > @schema_version -> raise "edge db has schema version #{v}, this build understands up to #{@schema_version}"
      v < @schema_version -> Sql.exec!(db, "PRAGMA user_version = #{@schema_version}")
      true -> :ok
    end
  end

  def close(db), do: Sqlite3.close(db)

  @doc "Append one event; returns its seq, or `{:error, reason}` on an IO/sqlite failure (nothing written)."
  def put(db, sid, topic, id, body, delta? \\ false) do
    case Sql.all(db, "INSERT INTO outbox(sid, topic, id, delta, body) VALUES (?1, ?2, ?3, ?4, ?5) RETURNING seq", [
           sid,
           topic,
           id,
           if(delta?, do: 1, else: 0),
           JSON.encode!(body)
         ]) do
      {:ok, [[seq]]} -> seq
      {:ok, other} -> {:error, {:unexpected, other}}
      {:error, e} -> {:error, e}
    end
  end

  @doc "Append `[{sid, topic, ev, delta?}]` in one transaction (one fsync); the seqs in order, or `{:error, reason}` with nothing written."
  def put_many(_db, []), do: []

  def put_many(db, [{sid, topic, ev, delta?}]),
    do: with(seq when is_integer(seq) <- put(db, sid, topic, ev["id"], ev, delta?), do: [seq])

  def put_many(db, rows) do
    txn(db, fn ->
      safe(fn ->
        for {sid, topic, ev, delta?} <- rows do
          case put(db, sid, topic, ev["id"], ev, delta?) do
            seq when is_integer(seq) -> seq
            {:error, e} -> throw({:sqlite, e})
          end
        end
      end)
    end)
  end

  # Run `fun` in a transaction; any {:error, _} or raise rolls back and is returned.
  defp txn(db, fun) do
    with :ok <- Sqlite3.execute(db, "BEGIN") do
      try do
        case fun.() do
          {:error, _} = e ->
            Sqlite3.execute(db, "ROLLBACK")
            e

          res ->
            case Sqlite3.execute(db, "COMMIT") do
              :ok ->
                res

              {:error, e} ->
                Sqlite3.execute(db, "ROLLBACK")
                {:error, e}
            end
        end
      rescue
        x ->
          Sqlite3.execute(db, "ROLLBACK")
          {:error, Exception.message(x)}
      end
    end
  end

  defp ok!({:ok, v}), do: v
  defp ok!({:error, e}), do: throw({:sqlite, e})

  defp safe(fun) do
    fun.()
  catch
    {:sqlite, e} -> {:error, e}
  end

  @doc "Rows with seq > after, ascending: `[%{seq, sid, topic, ev}]`."
  def page(db, after_seq, limit) do
    rows =
      case Sql.all(db, "SELECT seq, sid, topic, body FROM outbox WHERE seq > ?1 ORDER BY seq LIMIT ?2", [
             after_seq,
             limit
           ]) do
        {:ok, rows} -> rows
        {:error, _} -> []
      end

    for [s, sid, t, b] <- rows, do: %{"seq" => s, "sid" => sid, "topic" => t, "ev" => JSON.decode!(b)}
  end

  @doc """
  Mark rows up to and including `seq` acked by core (kept until `prune/2`) and remember the ack.
  """
  def ack(db, seq, now \\ System.os_time(:millisecond)) do
    txn(db, fn ->
      safe(fn ->
        ok!(Sql.all(db, "UPDATE outbox SET acked_at = ?2 WHERE seq <= ?1 AND acked_at IS NULL", [seq, now]))

        ok!(
          Sql.all(
            db,
            "INSERT INTO kv(k, v) VALUES ('acked', ?1) ON CONFLICT(k) DO UPDATE SET v = excluded.v WHERE CAST(v AS INTEGER) < CAST(excluded.v AS INTEGER)",
            [JSON.encode!(seq)]
          )
        )

        :ok
      end)
    end)
  end

  @doc "Delete acked rows acked before `before_ms`. Returns the number deleted."
  def prune(db, before_ms) do
    safe(fn ->
      ok!(Sql.all(db, "DELETE FROM outbox WHERE acked_at IS NOT NULL AND acked_at < ?1", [before_ms]))
      n = ok!(Sql.one(db, "SELECT changes()"))
      if n > 0, do: ok!(Sql.all(db, "PRAGMA incremental_vacuum"))
      n
    end)
  end

  @doc """
  Core's ack went backwards to `seq` (core.db restored): un-ack retained rows above it and
  lower the remembered ack. Returns `{retained_first_seq | nil, lost}` where `lost` counts acked
  seqs above `seq` that were already pruned and cannot be re-sent.
  """
  def unack(db, seq, acked) do
    txn(db, fn ->
      safe(fn ->
        ok!(Sql.all(db, "UPDATE outbox SET acked_at = NULL WHERE seq > ?1", [seq]))
        first = ok!(Sql.one(db, "SELECT min(seq) FROM outbox WHERE seq > ?1", [seq]))
        ok!(Sql.all(db, "INSERT OR REPLACE INTO kv(k, v) VALUES ('acked', ?1)", [JSON.encode!(seq)]))
        lost = if first == nil, do: acked - seq, else: max(min(first - 1, acked) - seq, 0)
        {first, lost}
      end)
    end)
  end

  @doc "Rows not yet acked by core."
  def count(db) do
    case Sql.one(db, "SELECT count(*) FROM outbox WHERE acked_at IS NULL") do
      {:ok, n} -> n
      {:error, e} -> {:error, e}
    end
  end

  @doc "Queue a tool_req frame durably; a req_id already queued is kept as is (dedupe)."
  def tool_put(db, %{"req_id" => id} = frame) when is_binary(id) do
    with {:ok, _} <-
           Sql.all(db, "INSERT OR IGNORE INTO tool_outbox(req_id, body, at) VALUES (?1, ?2, ?3)", [
             id,
             JSON.encode!(frame),
             System.os_time(:millisecond)
           ]),
         do: :ok
  end

  @doc "One queued tool_req by id, or nil."
  def tool_get(db, id) when is_binary(id) do
    case Sql.all(db, "SELECT body FROM tool_outbox WHERE req_id = ?1", [id]) do
      {:ok, [[b]]} -> JSON.decode!(b)
      _ -> nil
    end
  end

  @doc "Drop a queued tool_req once core answered it."
  def tool_del(db, id) when is_binary(id) do
    with {:ok, _} <- Sql.all(db, "DELETE FROM tool_outbox WHERE req_id = ?1", [id]), do: :ok
  end

  @doc "All queued tool_req frames, oldest first."
  def tool_all(db) do
    rows =
      case Sql.all(db, "SELECT body FROM tool_outbox ORDER BY at, req_id") do
        {:ok, rows} -> rows
        {:error, _} -> []
      end

    for [b] <- rows, do: JSON.decode!(b)
  end

  # Incremental auto-vacuum so pruned rows give disk back. A file made before this
  # (mode 0) is converted once by a VACUUM.
  defp incremental_vacuum(db) do
    {:ok, av} = Sql.one(db, "PRAGMA auto_vacuum")

    if av != 2 do
      Sql.exec!(db, "PRAGMA auto_vacuum=INCREMENTAL")
      Sql.exec!(db, "VACUUM")
    end
  end

  # records of the old per-command kv keys move into applied_cmds once
  defp move_cmd_keys(db) do
    Sql.exec!(
      db,
      "INSERT OR IGNORE INTO applied_cmds(id, body, at) SELECT substr(k, 5), v, CAST(strftime('%s','now') AS INTEGER) * 1000 FROM kv WHERE k LIKE 'cmd:%'"
    )

    Sql.exec!(db, "DELETE FROM kv WHERE k LIKE 'cmd:%'")
  end

  @applied_keep 10_000

  @doc "The record of command `id` (`%{\"status\" => ...}`), nil, or `{:error, e}` when the store cannot be read."
  def applied_get(db, id) do
    case Sql.one(db, "SELECT body FROM applied_cmds WHERE id = ?1", [id]) do
      {:ok, nil} -> nil
      {:ok, v} -> JSON.decode!(v)
      {:error, _} = e -> e
    end
  end

  @doc "Store the record of command `id`; only the newest #{@applied_keep} are kept."
  def applied_put(db, id, rec) do
    with {:ok, _} <-
           Sql.all(db, "INSERT OR REPLACE INTO applied_cmds(id, body, at) VALUES (?1, ?2, ?3)", [
             id,
             JSON.encode!(rec),
             System.os_time(:millisecond)
           ]),
         {:ok, _} <-
           Sql.all(
             db,
             "DELETE FROM applied_cmds WHERE id IN (SELECT id FROM applied_cmds ORDER BY at DESC, id LIMIT -1 OFFSET #{@applied_keep})"
           ) do
      :ok
    end
  end

  def kv_get(db, k) do
    case Sql.one(db, "SELECT v FROM kv WHERE k = ?1", [k]) do
      {:ok, nil} -> nil
      {:ok, v} -> JSON.decode!(v)
    end
  end

  def kv_put(db, k, v) do
    with {:ok, _} <- Sql.all(db, "INSERT OR REPLACE INTO kv(k, v) VALUES (?1, ?2)", [k, JSON.encode!(v)]), do: :ok
  end

  @doc "Writes several kv pairs in one transaction: `[{k, v}]`. All or nothing."
  def kv_put_many(_db, []), do: :ok

  def kv_put_many(db, pairs) do
    case txn(db, fn ->
           safe(fn ->
             Enum.each(pairs, &kv_write!(db, &1))
             :ok
           end)
         end) do
      :ok -> :ok
      {:error, _} = e -> e
      other -> {:error, other}
    end
  end

  defp kv_write!(db, {k, v}) do
    case Sql.all(db, "INSERT OR REPLACE INTO kv(k, v) VALUES (?1, ?2)", [k, JSON.encode!(v)]) do
      {:ok, _} -> :ok
      {:error, e} -> throw({:sqlite, e})
    end
  end

  @doc """
  Keep `bytes` in the edge blob dir (`<dir>/<ab>/<rest>`, raw bytes, written atomically) and
  return the reference an event carries instead of the bytes: `%{"sha256" => hex, "size" => n}`.
  """
  def blob_put(dir, bytes) when is_binary(bytes) do
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    path = blob_path(dir, sha)

    unless File.exists?(path) do
      File.mkdir_p!(Path.dirname(path))
      Raw.write_atomic!(:blob, path, bytes)
    end

    %{"sha256" => sha, "size" => byte_size(bytes)}
  end

  def blob_get(dir, sha) when is_binary(sha) and byte_size(sha) == 64, do: File.read(blob_path(dir, sha))
  def blob_get(_dir, _sha), do: {:error, :bad_hash}

  defp blob_path(dir, <<a::binary-size(2), rest::binary>>), do: Path.join([dir, a, rest])
end
