defmodule Polianka.Pages.Views do
  @moduledoc """
  Page view tables in a topic store (spec c15, lane L): the change log the pages read from, kept by SQLite
  triggers on `entities`, so a view row is written in the same transaction as the entity it comes from (no hole
  between the store and the view, the model's `DisplayNoHole`).

      view_meta(one, seq)                                  the view sequence (`views_seq`)
      view_transcript(seq, session, entry_id, ord, gone)   one row per transcript entry, `seq` = last change

  A page keeps a cursor (the last `seq` it applied) and asks `since/4` for what changed after it; the data comes
  from `entities` (the source), the view only says what changed and in which order. A view table that is missing
  (a dropped file, an older build) is recreated and refilled from `entities` by `migrate!/2` at store open, never
  from a cache. A read never folds the event log.

  The tables cost one index row per transcript entry; they are built in every mode (the switch only decides who
  serves the page), so `shadow` and a flip to `new` find them ready.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.Sql

  @type store :: GenServer.server() | {:conn, reference()}
  @type change :: %{seq: integer, entry_id: String.t(), ord: number | nil, entry: map | nil}

  @doc "DDL for schema `name`; `migrate!/2` runs it and refills a table it had to create."
  @spec schema(String.t()) :: [String.t()]
  def schema(name \\ "main") do
    [
      "CREATE TABLE IF NOT EXISTS #{name}.view_meta (one INTEGER PRIMARY KEY CHECK (one = 1), seq INTEGER NOT NULL)",
      "INSERT OR IGNORE INTO #{name}.view_meta (one, seq) VALUES (1, 0)",
      """
      CREATE TABLE IF NOT EXISTS #{name}.view_transcript (
        seq INTEGER NOT NULL, session TEXT NOT NULL, entry_id TEXT NOT NULL, ord REAL, gone INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (session, entry_id))
      """,
      "CREATE INDEX IF NOT EXISTS #{name}.view_transcript_seq ON view_transcript(session, seq)",
      "CREATE INDEX IF NOT EXISTS #{name}.view_transcript_ord ON view_transcript(session, ord) WHERE gone = 0",
      trigger(name, "view_tx_ins", "AFTER INSERT", "new", 0),
      trigger(name, "view_tx_upd", "AFTER UPDATE", "new", 0),
      trigger(name, "view_tx_del", "AFTER DELETE", "old", 1)
    ]
  end

  # entity id is "<session>/<entry_id>", topic is the session
  defp trigger(name, tname, on, row, gone) do
    """
    CREATE TRIGGER IF NOT EXISTS #{name}.#{tname} #{on} ON entities
    WHEN #{row}.kind = 'transcript_entry' AND #{row}.topic IS NOT NULL
    BEGIN
      UPDATE view_meta SET seq = seq + 1 WHERE one = 1;
      INSERT INTO view_transcript (seq, session, entry_id, ord, gone)
      VALUES ((SELECT seq FROM view_meta WHERE one = 1), #{row}.topic, substr(#{row}.id, length(#{row}.topic) + 2),
              json_extract(#{row}.data, '$.ord'), #{gone})
      ON CONFLICT (session, entry_id) DO UPDATE SET seq = excluded.seq, ord = excluded.ord, gone = excluded.gone;
    END
    """
  end

  @doc """
  Create the view tables and triggers on a writable connection (inside the writer's open transaction). A
  `view_transcript` that did not exist is filled from `entities` in entity order. Idempotent.
  """
  @spec migrate!(reference(), String.t()) :: :ok
  def migrate!(db, name \\ "main") do
    {:ok, had} = Sql.all(db, "SELECT 1 FROM #{name}.sqlite_master WHERE type = 'table' AND name = 'view_transcript'")
    Enum.each(schema(name), &Sql.exec!(db, &1))
    if had == [], do: refill!(db, name)
    :ok
  end

  defp refill!(db, name) do
    Sql.exec!(
      db,
      """
      INSERT OR IGNORE INTO #{name}.view_transcript (seq, session, entry_id, ord, gone)
      SELECT (SELECT seq FROM #{name}.view_meta WHERE one = 1) + row_number() OVER (ORDER BY rowid), topic,
             substr(id, length(topic) + 2), json_extract(data, '$.ord'), 0
      FROM #{name}.entities WHERE kind = 'transcript_entry' AND topic IS NOT NULL
      """
    )

    Sql.exec!(
      db,
      "UPDATE #{name}.view_meta SET seq = (SELECT coalesce(max(seq), 0) FROM #{name}.view_transcript) " <>
        "WHERE one = 1 AND seq < (SELECT coalesce(max(seq), 0) FROM #{name}.view_transcript)"
    )
  end

  @doc "The view sequence: the `seq` of the last change of any view (0 on an empty or view-less store)."
  @spec seq(store, keyword) :: {:ok, integer} | {:error, term}
  def seq(store, opts \\ []) do
    case q(store, "SELECT seq FROM view_meta WHERE one = 1", [], opts) do
      {:ok, [[n]]} -> {:ok, n}
      {:ok, []} -> {:ok, 0}
      e -> e
    end
  end

  @doc """
  Transcript changes of `session` after `cursor` (exclusive), oldest change first, at most `limit`. Each change
  carries the entry as stored now (`entry: nil` once deleted). `{:ok, changes, next_cursor}`: `next_cursor` is
  the last change's seq, or `cursor` when there is nothing new.
  """
  @spec since(store, String.t(), integer, keyword) :: {:ok, [change], integer} | {:error, term}
  def since(store, session, cursor, opts \\ []) do
    limit = Keyword.get(opts, :limit, 500)

    sql =
      "SELECT v.seq, v.entry_id, v.ord, v.gone, e.data FROM view_transcript v " <>
        "LEFT JOIN entities e ON e.kind = 'transcript_entry' AND e.id = v.session || '/' || v.entry_id " <>
        "WHERE v.session = ?1 AND v.seq > ?2 ORDER BY v.seq LIMIT ?3"

    with {:ok, rows} <- q(store, sql, [session, cursor, limit], opts) do
      changes =
        Enum.map(rows, fn [seq, eid, ord, gone, data] ->
          entry = if gone == 1 or is_nil(data), do: nil, else: JSON.decode!(data)
          %{seq: seq, entry_id: eid, ord: ord, entry: entry}
        end)

      next = if changes == [], do: cursor, else: List.last(changes).seq
      {:ok, changes, next}
    end
  end

  @doc """
  The stored entries of `session` newest first (decoded entity data), ord strictly below `before` when given,
  at most `limit`. Ordered by the view's ord index, the data from `entities`.
  """
  @spec page(store, String.t(), number | nil, pos_integer, keyword) :: {:ok, [map]} | {:error, term}
  def page(store, session, before, limit, opts \\ []) do
    {cond, params} = if before, do: {" AND v.ord < ?3", [session, limit, before]}, else: {"", [session, limit]}

    sql =
      "SELECT e.data FROM view_transcript v " <>
        "JOIN entities e ON e.kind = 'transcript_entry' AND e.id = v.session || '/' || v.entry_id " <>
        "WHERE v.session = ?1 AND v.gone = 0" <> cond <> " ORDER BY v.ord DESC LIMIT ?2"

    with {:ok, rows} <- q(store, sql, params, opts), do: {:ok, Enum.map(rows, fn [d] -> JSON.decode!(d) end)}
  end

  @doc "True when the view tables exist in `store` (false after a lost table, until the next store open)."
  @spec present?(store, keyword) :: boolean
  def present?(store, opts \\ []) do
    match?(
      {:ok, [_ | _]},
      q(store, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'view_transcript'", [], opts)
    )
  end

  @doc false
  # one bounded read: the store's read pool (never the topic server, never the link), or a raw test connection
  def q(store, sql, params, opts \\ [])
  def q({:conn, db}, sql, params, _opts), do: Sql.all(db, sql, params)

  def q(store, sql, params, opts) do
    case EventStore.pool_read(store, sql, params, Keyword.get(opts, :timeout, 2_000)) do
      {:ok, rows} -> {:ok, rows}
      {:error, _} = e -> e
      other -> {:error, {:store, other}}
    end
  end
end
