defmodule Polianka.Records.Sql do
  @moduledoc """
  The records tables in one SQLite store (topic store, machine store or hub store) and the write path that applies
  `Polianka.Records.Rules` inside the caller's transaction.

  Tables:

    * `records`: one row per `{kind, id, half}`, with a store-wide `seq` reassigned on every write (index on seq
      and on `(topic, seq)`): a reader pulls `WHERE seq > cursor`.
    * `records_seq`: the store's last seq (never goes down, also across deletes).
    * `record_cursors`: a reader's cursor per source, kept in the reader's own store.

  All functions take an open exqlite handle; `apply_ops/4` assumes the caller holds a transaction (the event store
  writer's group commit, or `transact/2` here).
  """

  alias Exqlite.Sqlite3
  alias Polianka.Records.{Record, Rules}

  @cols Enum.join(Record.cols(), ", ")
  @qmarks Enum.map_join(1..length(Record.cols()), ", ", &"?#{&1}")

  def schema(db \\ "main") do
    [
      """
      CREATE TABLE IF NOT EXISTS #{db}.records (
        seq INTEGER NOT NULL, kind TEXT NOT NULL, id TEXT NOT NULL, half TEXT NOT NULL, topic TEXT,
        owner TEXT, writer TEXT, version INTEGER NOT NULL, seen_version INTEGER, state TEXT, parent TEXT,
        data TEXT NOT NULL, reason TEXT, deadline_ms INTEGER, schema_v INTEGER NOT NULL, updated_ms INTEGER NOT NULL,
        PRIMARY KEY (kind, id, half))
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS #{db}.records_seq_ix ON records(seq)",
      "CREATE INDEX IF NOT EXISTS #{db}.records_topic_seq ON records(topic, seq)",
      "CREATE INDEX IF NOT EXISTS #{db}.records_parent ON records(parent) WHERE parent IS NOT NULL",
      "CREATE INDEX IF NOT EXISTS #{db}.records_open ON records(kind, state) WHERE half = 'request'",
      "CREATE TABLE IF NOT EXISTS #{db}.records_seq (one INTEGER PRIMARY KEY CHECK (one = 1), seq INTEGER NOT NULL)",
      "CREATE TABLE IF NOT EXISTS #{db}.record_cursors (reader TEXT NOT NULL, source TEXT NOT NULL, seq INTEGER NOT NULL, updated_ms INTEGER NOT NULL, PRIMARY KEY (reader, source))"
    ]
  end

  @doc "Create the tables (idempotent)."
  def create!(db, name \\ "main"), do: Enum.each(schema(name), &exec!(db, &1))

  @doc """
  Check and write `ops` as `writer`, all or nothing. `{:cursor, reader, source, seq}` ops store a reader's cursor
  (never moves back) in the same transaction: every op is checked against the store plus the effects of the
  ops before it; on the first rejection nothing is written. Returns `{:ok, written_records}` or
  `{:error, {index, reason}}`. Caller holds the transaction.
  """
  def apply_ops(db, writer, ops, now) do
    {cursors, ops} = Enum.split_with(ops, &match?({:cursor, _, _, _}, &1))

    with {:ok, _} = ok <- apply_record_ops(db, writer, ops, now) do
      Enum.each(cursors, fn {:cursor, reader, source, seq} -> cursor_put(db, reader, source, seq, now) end)
      ok
    end
  end

  defp apply_record_ops(_db, _writer, [], _now), do: {:ok, []}

  defp apply_record_ops(db, writer, ops, now) do
    Enum.reduce_while(Enum.with_index(ops), {:ok, %{}, []}, fn {op, i}, {:ok, over, order} ->
      lookup = fn k, id, h -> overlay(over, {k, id, h}, fn -> get(db, k, id, h) end) end
      children = fn ref -> children(db, over, ref) end

      case Rules.check(op, writer, now, lookup, children) do
        {:ok, recs} ->
          {over, order} = Enum.reduce(recs, {over, order}, &stage/2)
          {:cont, {:ok, over, order}}

        {:error, why} ->
          {:halt, {:error, {i, why}}}
      end
    end)
    |> case do
      {:ok, over, order} -> write(db, over, Enum.reverse(order))
      e -> e
    end
  end

  defp stage({:delete, k, id, h}, {over, order}),
    do: {Map.put(over, {k, id, h}, :deleted), [{k, id, h} | order -- [{k, id, h}]]}

  defp stage(%Record{} = r, {over, order}), do: {Map.put(over, key(r), r), [key(r) | order -- [key(r)]]}

  defp overlay(over, key, miss) do
    case Map.fetch(over, key) do
      {:ok, :deleted} -> nil
      {:ok, r} -> r
      :error -> miss.()
    end
  end

  defp children(db, over, ref) do
    stored = Enum.map(query!(db, "SELECT #{@cols} FROM records WHERE parent = ?1", [ref]), &Record.from_row/1)
    stored = Enum.reject(stored, &Map.has_key?(over, key(&1)))
    staged = for {_, %Record{parent: ^ref} = r} <- over, do: r
    stored ++ staged
  end

  defp write(db, over, keys) do
    last = last_seq(db)

    {recs, last} =
      Enum.reduce(keys, {[], last}, fn k, {acc, s} ->
        case Map.fetch!(over, k) do
          :deleted ->
            {kind, id, h} = k
            query!(db, "DELETE FROM records WHERE kind = ?1 AND id = ?2 AND half = ?3", [kind, id, h])
            {acc, s}

          %Record{} = r ->
            r = %{r | seq: s + 1}
            query!(db, "INSERT OR REPLACE INTO records (#{@cols}) VALUES (#{@qmarks})", Record.to_row(r))
            {[r | acc], s + 1}
        end
      end)

    query!(db, "INSERT INTO records_seq (one, seq) VALUES (1, ?1) ON CONFLICT(one) DO UPDATE SET seq = ?1", [last])
    {:ok, Enum.reverse(recs)}
  end

  def last_seq(db) do
    case query!(db, "SELECT seq FROM records_seq WHERE one = 1", []) do
      [[s]] -> s
      [] -> 0
    end
  end

  def get(db, kind, id, half) do
    case query!(db, "SELECT #{@cols} FROM records WHERE kind = ?1 AND id = ?2 AND half = ?3", [kind, id, half]) do
      [row] -> Record.from_row(row)
      [] -> nil
    end
  end

  @doc """
  Records after `cursor`, oldest first, at most `limit`. Filters (keyword): `topic`, `kinds`, `owner`, `half`.
  Returns `{records, next_cursor}`; `next_cursor` is the last returned seq (or `cursor` when none).
  """
  def since(db, cursor, filters \\ [], limit \\ 500) do
    {where, params} = filters_sql(filters, [cursor], ["seq > ?1"])
    n = length(params) + 1
    sql = "SELECT #{@cols} FROM records WHERE #{Enum.join(where, " AND ")} ORDER BY seq LIMIT ?#{n}"
    recs = Enum.map(query!(db, sql, params ++ [limit]), &Record.from_row/1)
    {recs, if(recs == [], do: cursor, else: List.last(recs).seq)}
  end

  @doc "All current records matching filters (no cursor)."
  def list(db, filters \\ []) do
    {where, params} = filters_sql(filters, [], ["1 = 1"])

    Enum.map(
      query!(db, "SELECT #{@cols} FROM records WHERE #{Enum.join(where, " AND ")} ORDER BY seq", params),
      &Record.from_row/1
    )
  end

  defp filters_sql(filters, params, where) do
    Enum.reduce(filters, {where, params}, fn
      {_, nil}, acc ->
        acc

      {:kinds, ks}, {w, p} ->
        in_clause(w, p, "kind", ks)

      {:states, ss}, {w, p} ->
        in_clause(w, p, "state", ss)

      {col, v}, {w, p} when col in [:topic, :owner, :half, :kind, :parent] ->
        {w ++ ["#{col} = ?#{length(p) + 1}"], p ++ [v]}
    end)
  end

  defp in_clause(w, p, col, vals) do
    marks = Enum.map_join(Enum.with_index(vals, length(p) + 1), ", ", fn {_, i} -> "?#{i}" end)
    {w ++ ["#{col} IN (#{marks})"], p ++ vals}
  end

  def cursor_get(db, reader, source) do
    case query!(db, "SELECT seq FROM record_cursors WHERE reader = ?1 AND source = ?2", [reader, source]) do
      [[s]] -> s
      [] -> 0
    end
  end

  def cursor_put(db, reader, source, seq, now) do
    query!(
      db,
      "INSERT INTO record_cursors (reader, source, seq, updated_ms) VALUES (?1, ?2, ?3, ?4) " <>
        "ON CONFLICT(reader, source) DO UPDATE SET seq = max(seq, ?3), updated_ms = ?4",
      [reader, source, seq, now]
    )

    :ok
  end

  @doc "Run `fun` in a write transaction on a raw handle (stores without a group-commit writer, and tests)."
  def transact(db, fun) do
    exec!(db, "BEGIN IMMEDIATE")

    try do
      case fun.() do
        {:ok, _} = ok ->
          exec!(db, "COMMIT")
          ok

        other ->
          exec!(db, "ROLLBACK")
          other
      end
    rescue
      e ->
        _ = Sqlite3.execute(db, "ROLLBACK")
        reraise e, __STACKTRACE__
    end
  end

  defp key(%Record{kind: k, id: id, half: h}), do: {k, id, h}

  defp exec!(db, sql) do
    case Sqlite3.execute(db, sql) do
      :ok -> :ok
      {:error, e} -> raise "sqlite: #{e} in #{String.slice(sql, 0, 80)}"
    end
  end

  defp query!(q, sql, params) when is_function(q, 2), do: q.(sql, params)

  defp query!(db, sql, params) do
    {:ok, st} = Sqlite3.prepare(db, sql)

    try do
      :ok = Sqlite3.bind(st, params)
      {:ok, rows} = Sqlite3.fetch_all(db, st)
      rows
    after
      Sqlite3.release(db, st)
    end
  end
end
