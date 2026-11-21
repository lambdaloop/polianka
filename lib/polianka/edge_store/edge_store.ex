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

  def open(path) do
    File.mkdir_p!(Path.dirname(path))
    {:ok, db} = Sqlite3.open(path)
    for s <- [
          "PRAGMA locking_mode=EXCLUSIVE",
          "PRAGMA journal_mode=WAL",
          "PRAGMA synchronous=FULL",
          "CREATE TABLE IF NOT EXISTS outbox (seq INTEGER PRIMARY KEY AUTOINCREMENT, sid TEXT NOT NULL, topic TEXT NOT NULL, id TEXT NOT NULL, delta INTEGER NOT NULL DEFAULT 0, body TEXT NOT NULL)",
          "CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT NOT NULL)"
        ],
        do: Sql.exec!(db, s)
    # Force the exclusive lock now so a second opener fails fast instead of later.
    Sql.exec!(db, "BEGIN IMMEDIATE")
    Sql.exec!(db, "COMMIT")
    # A fresh file after a delete must not restart seqs below what core already acked.
    case kv_get(db, "acked") do
      nil -> :ok
      a ->
        {:ok, max} = Sql.one(db, "SELECT coalesce(max(seq), 0) FROM outbox")
        if max < a, do: Sql.exec!(db, "INSERT OR REPLACE INTO sqlite_sequence(name, seq) VALUES ('outbox', #{a})")
    end
    db
  end

  def close(db), do: Sqlite3.close(db)

  @doc "Append one event; returns its seq."
  def put(db, sid, topic, id, body, delta? \\ false) do
    {:ok, rows} =
      Sql.all(db, "INSERT INTO outbox(sid, topic, id, delta, body) VALUES (?1, ?2, ?3, ?4, ?5) RETURNING seq", [
        sid, topic, id, if(delta?, do: 1, else: 0), JSON.encode!(body)
      ])
    [[seq]] = rows
    seq
  end

  @doc "Rows with seq > after, ascending: `[%{seq, sid, topic, ev}]`."
  def page(db, after_seq, limit) do
    {:ok, rows} = Sql.all(db, "SELECT seq, sid, topic, body FROM outbox WHERE seq > ?1 ORDER BY seq LIMIT ?2", [after_seq, limit])
    for [s, sid, t, b] <- rows, do: %{"seq" => s, "sid" => sid, "topic" => t, "ev" => JSON.decode!(b)}
  end

  @doc "Drop rows up to and including `seq` (acked by core) and remember the ack."
  def ack(db, seq) do
    Sql.exec!(db, "BEGIN")
    {:ok, _} = Sql.all(db, "DELETE FROM outbox WHERE seq <= ?1", [seq])
    {:ok, _} = Sql.all(db, "INSERT INTO kv(k, v) VALUES ('acked', ?1) ON CONFLICT(k) DO UPDATE SET v = excluded.v WHERE CAST(v AS INTEGER) < CAST(excluded.v AS INTEGER)", [JSON.encode!(seq)])
    Sql.exec!(db, "COMMIT")
    :ok
  end

  def count(db) do
    {:ok, n} = Sql.one(db, "SELECT count(*) FROM outbox")
    n
  end

  def kv_get(db, k) do
    case Sql.one(db, "SELECT v FROM kv WHERE k = ?1", [k]) do
      {:ok, nil} -> nil
      {:ok, v} -> JSON.decode!(v)
    end
  end

  def kv_put(db, k, v) do
    {:ok, _} = Sql.all(db, "INSERT OR REPLACE INTO kv(k, v) VALUES (?1, ?2)", [k, JSON.encode!(v)])
    :ok
  end
end
