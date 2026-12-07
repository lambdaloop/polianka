defmodule Polianka.EventStore.Sql do
  @moduledoc "core.db schema and small exqlite helpers used by the writer only."
  alias Exqlite.Sqlite3

  @event_cols ~w(rowid id topic seq node gen ts received_at type class takeaway origin v payload ext_seq)
  def event_cols, do: @event_cols

  @doc "Schema statements; `db` is the schema name (\"main\" or an attached backup)."
  def schema(db \\ "main") do
    [
      """
      CREATE TABLE IF NOT EXISTS #{db}.events (
        rowid INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, topic TEXT NOT NULL, seq INTEGER NOT NULL,
        node TEXT, gen TEXT, ts TEXT NOT NULL, received_at TEXT NOT NULL, type TEXT NOT NULL,
        class TEXT NOT NULL, takeaway TEXT, origin TEXT NOT NULL, v INTEGER NOT NULL, payload TEXT NOT NULL,
        ext_seq INTEGER, UNIQUE (topic, seq))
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
    ] ++ Polianka.Records.Sql.schema(db)
  end

  @doc "Schema upgrades for files created by older builds (run after `schema/1`)."
  def migrate!(db, name \\ "main") do
    {:ok, cols} = all(db, "SELECT name FROM pragma_table_info('events', '#{name}')")

    unless ["ext_seq"] in cols do
      exec!(db, "ALTER TABLE #{name}.events ADD COLUMN ext_seq INTEGER")
    end

    unless ["enc"] in cols do
      exec!(db, "ALTER TABLE #{name}.events ADD COLUMN enc TEXT")
    end

    exec!(db, "CREATE INDEX IF NOT EXISTS #{name}.events_ext_seq ON events(topic, ext_seq) WHERE ext_seq IS NOT NULL")
    exec!(db, "CREATE INDEX IF NOT EXISTS #{name}.events_node ON events(node) WHERE node IS NOT NULL")

    # Latest post/result/stop per session, read by every topic page (Read.last_updates).
    exec!(
      db,
      "CREATE INDEX IF NOT EXISTS #{name}.events_topic_update ON events(topic, node) " <>
        "WHERE type IN ('post.created','result.created','session.stopped') " <>
        "AND takeaway IS NOT NULL AND node IS NOT NULL"
    )

    # Hot read paths (docs: dev/sessions/db-concurrency): transcript pages sorted by ord,
    # tool results by call id, and per-topic tails by rowid. Without them these were
    # 50-400 ms scans with temp b-tree sorts; with them < 1 ms.
    exec!(
      db,
      "CREATE INDEX IF NOT EXISTS #{name}.entities_tx_ord ON entities(topic, json_extract(data, '$.ord')) " <>
        "WHERE kind = 'transcript_entry'"
    )

    exec!(
      db,
      "CREATE INDEX IF NOT EXISTS #{name}.entities_tx_cid ON entities(topic, json_extract(data, '$.body.tool.call_id')) " <>
        "WHERE kind = 'transcript_entry'"
    )

    exec!(db, "CREATE INDEX IF NOT EXISTS #{name}.events_topic_rowid ON events(topic, rowid)")
    # page view tables (lane L, spec c15): trigger-kept change log of transcript entries; refilled when missing
    Polianka.Pages.Views.migrate!(db, name)
    exec!(db, "PRAGMA #{name}.optimize")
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

  @doc "True for SQLITE_FULL style errors (also ENOSPC/EDQUOT spelled out by the VFS)."
  def full?(reason) when is_binary(reason), do: reason =~ ~r/full|quota|no space/i
  def full?(_), do: false

  @doc """
  True for SQLITE_IOERR. On NFS, ENOSPC and EDQUOT often surface only at write/fsync
  time as a generic "disk I/O error"; the writer treats it like FULL (read-only +
  banner + probe) instead of crashing, and runs a disk check to tell the two apart.
  """
  def ioerr?(reason) when is_binary(reason), do: reason =~ ~r/disk i\/o error|ioerr/i
  def ioerr?(_), do: false
end
