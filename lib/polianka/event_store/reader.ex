defmodule Polianka.EventStore.Reader do
  @moduledoc """
  Reads. The SQL runs on the writer's connection (exclusive WAL allows no second
  connection, see `Polianka.EventStore`); every call is bounded by a timeout and a
  row limit, and JSON decoding plus upcasting run here, in the caller's process.
  `stream/3` pages through the log 1,000 rows per call, so a full replay never holds
  the writer for more than one page.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.Sql
  alias Polianka.Protocol.Upcast

  @store Polianka.EventStore
  @timeout 10_000
  @page 1_000
  @cols Enum.join(Sql.event_cols(), ", ")

  def read(topic, after_seq, limit), do: read(@store, topic, after_seq, limit)

  @doc "Events of `topic` with seq > after_seq, at most `limit`, decoded and upcast."
  def read(store, topic, after_seq, limit, timeout \\ @timeout) do
    with {:ok, rows} <-
           q(store, "SELECT #{@cols} FROM events WHERE topic = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3", [topic, after_seq, limit], timeout),
         do: {:ok, Enum.map(rows, &decode/1)}
  end

  def stream(fun), do: stream(@store, :all, fun)
  def stream(topic, fun), do: stream(@store, topic, fun)

  @doc "Call `fun` on every event (of `topic` or `:all`, in rowid order). Returns :ok or {:error, _}."
  def stream(store, topic, fun), do: page(store, topic, 0, fun)

  defp page(store, topic, after_rowid, fun) do
    {sql, params} =
      case topic do
        :all -> {"SELECT #{@cols} FROM events WHERE rowid > ?1 ORDER BY rowid LIMIT ?2", [after_rowid, @page]}
        t -> {"SELECT #{@cols} FROM events WHERE topic = ?3 AND rowid > ?1 ORDER BY rowid LIMIT ?2", [after_rowid, @page, t]}
      end

    case q(store, sql, params, @timeout) do
      {:ok, []} ->
        :ok

      {:ok, rows} ->
        Enum.each(rows, &fun.(decode(&1)))
        if length(rows) < @page, do: :ok, else: page(store, topic, hd(List.last(rows)), fun)

      e ->
        e
    end
  end

  def last_seq(topic), do: last_seq(@store, topic)

  def last_seq(store, topic) do
    case q(store, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [topic], @timeout) do
      {:ok, [[n]]} -> n
      e -> e
    end
  end

  def topics(store \\ @store) do
    case q(store, "SELECT topic FROM events GROUP BY topic", [], @timeout) do
      {:ok, rows} -> Enum.map(rows, &hd/1)
      e -> e
    end
  end

  def count(store \\ @store) do
    case q(store, "SELECT count(*) FROM events", [], 60_000) do
      {:ok, [[n]]} -> n
      e -> e
    end
  end

  def checkpoint_get(topic), do: checkpoint_get(@store, topic)

  def checkpoint_get(store, topic) do
    case q(store, "SELECT seq, term FROM checkpoints WHERE topic = ?1", [topic], @timeout) do
      {:ok, [[seq, bin]]} -> {seq, bin |> EventStore.unzstd() |> :erlang.binary_to_term()}
      {:ok, []} -> nil
      e -> e
    end
  end

  def entity_get(kind, id), do: entity_get(@store, kind, id)

  def entity_get(store, kind, id) do
    case q(store, "SELECT data FROM entities WHERE kind = ?1 AND id = ?2", [kind, id], @timeout) do
      {:ok, [[d]]} -> JSON.decode!(d)
      {:ok, []} -> nil
      e -> e
    end
  end

  def entities(kind, topic), do: entities(@store, kind, topic)

  @doc "All entities of `kind` in `topic` as `{id, map}`."
  def entities(store, kind, topic) do
    case q(store, "SELECT id, data FROM entities WHERE kind = ?1 AND topic IS ?2 ORDER BY rowid", [kind, topic], 60_000) do
      {:ok, rows} -> Enum.map(rows, fn [id, d] -> {id, JSON.decode!(d)} end)
      e -> e
    end
  end

  @doc false
  def q(store, sql, params, timeout), do: EventStore.call(store, {:q, sql, params}, timeout)

  @doc "Row (in `Sql.event_cols/0` order) to the event map, payload decoded and upcast."
  def decode([rowid, id, topic, seq, node, gen, ts, rat, type, class, take, origin, v, payload]) do
    cur = Upcast.current_version()

    %{
      "rowid" => rowid,
      "id" => id,
      "topic" => topic,
      "seq" => seq,
      "node" => node,
      "gen" => gen,
      "ts" => ts,
      "received_at" => rat,
      "type" => type,
      "class" => class,
      "takeaway" => take,
      "origin" => origin,
      "v" => max(v, cur),
      "payload" => Upcast.upcast(type, JSON.decode!(payload), v)
    }
  end
end
