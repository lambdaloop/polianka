defmodule Polianka.EventStore.Reader do
  @moduledoc """
  Reads. The SQL runs on the read pool (`Polianka.EventStore.ReadPool`, see
  docs/read-pool.md): read-only connections beside the writer, so reads never wait
  behind appends and appends never wait behind reads. Every call is bounded by a
  timeout (sqlite3_interrupt past it) and a row limit; JSON decoding plus upcasting
  run here, in the caller's process. `stream/3` pages through the log 1,000 rows per
  call, `read/4` is capped at 1,000 rows and `entities/3` pages 500 rows per call,
  so no read holds a pool connection for more than one page.
  """
  alias Polianka.EventStore
  alias Polianka.EventStore.Sql

  @store Polianka.EventStore
  @timeout 10_000
  @page 1_000
  @max_limit 1_000
  @ent_page 500
  @cols Enum.join(Sql.event_cols(), ", ")

  def read(topic, after_seq, limit), do: read(@store, topic, after_seq, limit)

  @doc "Events of `topic` with seq > after_seq, at most `limit`, decoded and upcast."
  def read(store, topic, after_seq, limit, timeout \\ @timeout) do
    with {:ok, rows} <-
           q(
             store,
             "SELECT #{@cols} FROM events WHERE topic = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3",
             [topic, after_seq, min(limit, @max_limit)],
             timeout
           ),
         do: {:ok, Enum.map(rows, &decode/1)}
  end

  @doc "Events of `topic` with `type`: the newest `limit`, returned oldest first. The filter runs in SQL."
  def of_type(store, topic, type, limit, timeout \\ @timeout) do
    with {:ok, rows} <-
           q(
             store,
             "SELECT #{@cols} FROM events WHERE topic = ?1 AND type = ?2 ORDER BY seq DESC LIMIT ?3",
             [topic, type, min(limit, @max_limit)],
             timeout
           ) do
      {:ok, rows |> Enum.map(&decode/1) |> Enum.reverse()}
    end
  end

  def stream(fun), do: stream(@store, :all, fun)
  def stream(topic, fun), do: stream(@store, topic, fun)

  @doc """
  Call `fun` on every event, in pages of #{1000} rows. `:all` walks rowid order; a
  topic walks its seq order (the `(topic, seq)` index, so every page is an index range
  and costs the same however large the topic is). Returns :ok or {:error, _}.
  """
  def stream(store, topic, fun), do: page(store, topic, 0, fun)

  defp page(store, topic, after_key, fun) do
    {sql, params} =
      case topic do
        :all -> {"SELECT #{@cols} FROM events WHERE rowid > ?1 ORDER BY rowid LIMIT ?2", [after_key, @page]}
        t -> {"SELECT #{@cols} FROM events WHERE topic = ?3 AND seq > ?1 ORDER BY seq LIMIT ?2", [after_key, @page, t]}
      end

    case q(store, sql, params, @timeout) do
      {:ok, []} ->
        :ok

      {:ok, rows} ->
        Enum.each(rows, &fun.(decode(&1)))
        # rowid is column 1, seq column 4 of @cols
        key = if topic == :all, do: hd(List.last(rows)), else: Enum.at(List.last(rows), 3)
        if length(rows) < @page, do: :ok, else: page(store, topic, key, fun)

      e ->
        e
    end
  end

  @doc "The `{topic, seq}` of the stored event with this id (ids are global across topics), or nil."
  def id_holder(store, id) do
    case q(store, "SELECT topic, seq FROM events WHERE id = ?1", [id], @timeout) do
      {:ok, [[topic, seq]]} -> {topic, seq}
      {:ok, []} -> nil
      e -> e
    end
  end

  def last_seq(topic), do: last_seq(@store, topic)

  def last_seq(store, topic) do
    case q(store, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [topic], @timeout) do
      {:ok, [[n]]} -> n
      e -> e
    end
  end

  def last_ext_seq(topic), do: last_ext_seq(@store, topic)

  @doc "Highest ext-assigned seq (`\"ext_seq\"`) stored for `topic`, 0 when none (indexed)."
  def last_ext_seq(store, topic) do
    case q(
           store,
           "SELECT coalesce(max(ext_seq), 0) FROM events WHERE topic = ?1 AND ext_seq IS NOT NULL",
           [topic],
           @timeout
         ) do
      {:ok, [[n]]} -> n
      e -> e
    end
  end

  # Loose index scan over UNIQUE(topic, seq): one index seek per topic instead of reading the
  # whole index (a cold `GROUP BY topic` on 175K events held the writer for >2 s at boot).
  @topics_sql """
  WITH RECURSIVE t(x) AS (SELECT min(topic) FROM events
    UNION ALL SELECT (SELECT min(topic) FROM events WHERE topic > t.x) FROM t WHERE t.x IS NOT NULL)
  SELECT x FROM t WHERE x IS NOT NULL
  """
  def topics_sql, do: @topics_sql

  def topics(store \\ @store, timeout \\ @timeout) do
    case q(store, @topics_sql, [], timeout) do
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

  @doc "All entities of `kind` in `topic` as `{id, map}`, fetched #{@ent_page} rows per writer call."
  def entities(store, kind, topic), do: ent_page(store, kind, topic, 0, [])

  defp ent_page(store, kind, topic, after_rowid, acc) do
    sql = "SELECT rowid, id, data FROM entities WHERE kind = ?1 AND topic IS ?2 AND rowid > ?3 ORDER BY rowid LIMIT ?4"

    case q(store, sql, [kind, topic, after_rowid, @ent_page], @timeout) do
      {:ok, rows} ->
        acc = Enum.reduce(rows, acc, fn [_, id, d], acc -> [{id, JSON.decode!(d)} | acc] end)

        if length(rows) < @ent_page,
          do: Enum.reverse(acc),
          else: ent_page(store, kind, topic, hd(List.last(rows)), acc)

      e ->
        e
    end
  end

  @doc false
  def q(store, sql, params, timeout), do: EventStore.pool_read(store, sql, params, timeout)

  @doc "Stored payload column to JSON text: a zstd blob (enc `z`, spec 22) is decompressed, text passes through."
  def payload(<<0x28, 0xB5, 0x2F, 0xFD, _::binary>> = z), do: EventStore.unzstd(z)
  def payload(text), do: text

  @doc "Row (in `Sql.event_cols/0` order) to the event map, payload decoded and upcast."
  def decode([rowid, id, topic, seq, node, gen, ts, rat, type, class, take, origin, v, payload, ext_seq]) do
    ev =
      EventStore.Upcast.upcast(%{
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
        "v" => v,
        "payload" => payload |> payload() |> JSON.decode!()
      })

    if ext_seq, do: Map.put(ev, "ext_seq", ext_seq), else: ev
  end
end
