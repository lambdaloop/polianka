defmodule Polianka.EventStore.Sql do
  @moduledoc "core.db schema and small exqlite helpers used by the writer only."
  alias Exqlite.Sqlite3

  @event_cols ~w(rowid id topic seq node gen ts received_at type class takeaway origin v payload)
  def event_cols, do: @event_cols

  @doc "Schema statements; `db` is the schema name (\"main\" or an attached backup)."
  def schema(db \\ "main") do
    [
      """
      CREATE TABLE IF NOT EXISTS #{db}.events (
        rowid INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, topic TEXT NOT NULL, seq INTEGER NOT NULL,
        node TEXT, gen TEXT, ts TEXT NOT NULL, received_at TEXT NOT NULL, type TEXT NOT NULL,
        class TEXT NOT NULL, takeaway TEXT, origin TEXT NOT NULL, v INTEGER NOT NULL, payload TEXT NOT NULL,
        UNIQUE (topic, seq))
      """,
      "CREATE INDEX IF NOT EXISTS #{db}.events_type ON events(type)",
      """
      CREATE TABLE IF NOT EXISTS #{db}.entities (
        rowid INTEGER PRIMARY KEY, kind TEXT NOT NULL, id TEXT NOT NULL, topic TEXT,
        data TEXT NOT NULL, updated_ms INTEGER NOT NULL, UNIQUE (kind, id))
      """,
      "CREATE INDEX IF NOT EXISTS #{db}.entities_topic ON entities(kind, topic)",
      "CREATE INDEX IF NOT EXISTS #{db}.entities_updated ON entities(updated_ms)",
      "CREATE TABLE IF NOT EXISTS #{db}.checkpoints (topic TEXT PRIMARY KEY, seq INTEGER NOT NULL, term BLOB NOT NULL, updated_ms INTEGER NOT NULL)",
      """
      CREATE TABLE IF NOT EXISTS #{db}.blobs (
        sha256 TEXT PRIMARY KEY, bytes INTEGER NOT NULL, stored_bytes INTEGER NOT NULL, mime TEXT,
        origin TEXT NOT NULL, created_at TEXT NOT NULL)
      """,
      "CREATE TABLE IF NOT EXISTS #{db}.meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)",
      """
      CREATE TABLE IF NOT EXISTS #{db}.lease (
        one INTEGER PRIMARY KEY CHECK (one = 1), host TEXT NOT NULL, os_pid TEXT NOT NULL, boot TEXT NOT NULL,
        since TEXT NOT NULL, heartbeat_ms INTEGER NOT NULL)
      """
    ]
  end

  def exec!(db, sql) do
    case Sqlite3.execute(db, sql) do
      :ok -> :ok
      {:error, e} -> raise "sqlite: #{e} in #{String.slice(sql, 0, 80)}"
    end
  end

  @doc "Run a query with params, return all rows or {:error, reason}."
  def all(db, sql, params \\ []) do
    with {:ok, st} <- Sqlite3.prepare(db, sql) do
      try do
        with :ok <- Sqlite3.bind(st, params), {:ok, rows} <- Sqlite3.fetch_all(db, st), do: {:ok, rows}
      after
        Sqlite3.release(db, st)
      end
    end
  end

  def one(db, sql, params \\ []) do
    case all(db, sql, params) do
      {:ok, [[v | _] | _]} -> {:ok, v}
      {:ok, _} -> {:ok, nil}
      e -> e
    end
  end

  @doc "Execute a cached prepared statement (no result rows)."
  def run(db, st, params) do
    :ok = Sqlite3.bind(st, params)
    res = Sqlite3.step(db, st)
    Sqlite3.reset(st)

    case res do
      :done -> :ok
      {:row, _} -> :ok
      {:error, _} = e -> e
    end
  end

  def row(db, st, params) do
    :ok = Sqlite3.bind(st, params)
    res = Sqlite3.step(db, st)
    Sqlite3.reset(st)

    case res do
      {:row, r} -> {:ok, r}
      :done -> {:ok, nil}
      e -> e
    end
  end

  @doc "True for SQLITE_FULL style errors."
  def full?(reason) when is_binary(reason), do: reason =~ ~r/full/i
  def full?(_), do: false
end
