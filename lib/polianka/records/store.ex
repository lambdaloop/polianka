defmodule Polianka.Records.Store do
  @moduledoc """
  The records API every lane uses. A store is one of:

    * an event store server (name or pid): the topic store or the hub store; writes go through its group commit
      (`Polianka.EventStore.records/4`), reads through its read pool;
    * `{:conn, db}`: a raw exqlite handle (machine store, tests); writes run in `Records.Sql.transact/2`.

  Every successful write broadcasts a hint `{:records_hint, source, last_seq}` on the PubSub channel
  `"records:" <> source` (c10 section 2: hints only say "pull"; a lost hint is repaired by the reader's timer pull).
  `source` is the store's name for cursors: `store_id/1`.
  """

  alias Polianka.EventStore
  alias Polianka.Records.{Record, Sql}

  @type store :: GenServer.server() | {:conn, reference()}

  @doc "Write ops as `writer` (see `Polianka.Records.Rules`). `{:ok, written}` or `{:error, {index, reason}}`."
  @spec write(store(), String.t(), [tuple()]) :: {:ok, [Record.t()]} | {:error, term()}
  def write(store, writer, ops) when is_list(ops) do
    res =
      case store do
        # one SQLite connection takes one transaction at a time: serialize writers of the same connection
        # (resource `{module, db}`, requester `self()`: a shared requester would let every writer in at once)
        {:conn, db} ->
          :global.trans({{__MODULE__, db}, self()}, fn ->
            Sql.transact(db, fn -> Sql.apply_ops(db, writer, ops, now_ms()) end)
          end)

        server ->
          EventStore.records(server, writer, ops)
      end

    with {:ok, [_ | _] = recs} <- res, do: hint(store, List.last(recs).seq)
    res
  end

  # Convenience wrappers, one op each.
  def want(store, writer, kind, id, fields), do: one(write(store, writer, [{:want, kind, id, Map.new(fields)}]))
  def see(store, writer, kind, id, fields), do: one(write(store, writer, [{:see, kind, id, Map.new(fields)}]))
  def finish(store, writer, kind, id, reason), do: write(store, writer, [{:end, kind, id, reason}])
  def request(store, writer, kind, id, fields), do: one(write(store, writer, [{:request, kind, id, Map.new(fields)}]))

  def advance(store, writer, kind, id, state, fields \\ %{}),
    do: one(write(store, writer, [{:advance, kind, id, state, Map.new(fields)}]))

  defp one({:ok, [r | _]}), do: {:ok, r}
  defp one({:ok, []}), do: {:ok, :unchanged}
  defp one(e), do: e

  @doc "Current record or nil."
  def get(store, kind, id, half), do: Sql.get(reader(store), kind, id, half)

  @doc "Wanted and seen halves together: `%{wanted: r | nil, seen: r | nil}`."
  def pair(store, kind, id), do: %{wanted: get(store, kind, id, "wanted"), seen: get(store, kind, id, "seen")}

  @doc """
  True when the seen half describes the current wanted version (rule 2): a caller that changed a setting waits for
  this, never for a bare "ready".
  """
  def caught_up?(%{wanted: %Record{version: v}, seen: %Record{seen_version: v}}), do: true
  def caught_up?(_), do: false

  @doc "Pull: records after `cursor` matching filters (see `Records.Sql.since/4`). `{records, next_cursor}`."
  def since(store, cursor, filters \\ [], limit \\ 500), do: Sql.since(reader(store), cursor, filters, limit)

  def list(store, filters \\ []), do: Sql.list(reader(store), filters)
  def last_seq(store), do: Sql.last_seq(reader(store))

  @doc "A reader's stored cursor for `source` (kept in the reader's own store)."
  def cursor(store, reader, source), do: Sql.cursor_get(reader(store), reader, source)

  def put_cursor(store, reader, source, seq) do
    with {:ok, _} <- write(store, reader, [{:cursor, reader, source, seq}]), do: :ok
  end

  @doc "Subscribe the caller to hints from `source`."
  def subscribe(source), do: Polianka.PubSubSafe.subscribe("records:" <> source)

  @doc "Cursor name of a store."
  def store_id({:conn, db}), do: "conn:" <> inspect(db)
  def store_id(name) when is_atom(name), do: Atom.to_string(name)
  def store_id(pid) when is_pid(pid), do: inspect(pid)
  def store_id({:via, _, key}), do: inspect(key)
  def store_id(other), do: inspect(other)

  defp hint(store, seq) do
    # a hint is only a nudge (readers also pull on a timer): never fail a write over PubSub starting or stopping
    try do
      _ = Polianka.PubSubSafe.broadcast("records:" <> store_id(store), {:records_hint, store_id(store), seq})
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  # Reads: a raw handle as is; an event store via its read pool, as a query function.
  defp reader({:conn, db}), do: db

  defp reader(server) do
    fn sql, params ->
      case EventStore.pool_read(server, sql, params, Polianka.Config.get(:store_call_ms)) do
        {:ok, rows} -> rows
        {:error, e} -> raise "records read failed: #{inspect(e)}"
      end
    end
  end

  defp now_ms, do: System.os_time(:millisecond)
end
