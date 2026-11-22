defmodule Polianka.Import do
  @moduledoc """
  One-shot (and delta) import of a TS hub database into the event store (§13a).

  * events, in rowid order, keeping rowid, id, topic, seq, node, gen, ts, received_at,
    class, takeaway and origin; payloads are upcast to the current version on the way
    in (stored with `v = current_version()`).
  * only the LAST `node.snapshot` per node is kept (the hub kept every one).
  * §4.2 dropped types (`Polianka.Protocol.Generated.dropped_events/0`) are skipped.
  * `blobs` rows in state `complete` → `Polianka.Blobs` files + index rows. The source
    bytes are read from `<blob_src>/<ab>/<cd>/<sha>` (the hub's `data_dir/blobs`);
    rows whose file is missing are counted, not imported.
  * `transcript_entries` → entities of kind `"transcript_entry"`, id `"<node>/<entry_id>"`,
    topic = node; the data map holds the row (`body` decoded).

  Resumable: the last imported source rowid of each table is kept in `meta`
  (`import.events` in the same transaction as the events; `import.transcript` and
  `import.blobs` right after their idempotent upserts), so a rerun only copies the delta.
  A delta run keeps a snapshot imported earlier even if the node has a newer one now. The hub db is opened read-only.
  The `topic_ingest` cursors are refreshed after every successful import, including a
  delta with no new events. Stop both hubs for the final cutover import so the source
  cursors and the destination are not changing concurrently.
  """
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.Sql
  alias Polianka.Topic.Ingest

  @batch 2_000

  @type stats :: %{
          events: non_neg_integer,
          skipped_dropped: non_neg_integer,
          skipped_snapshots: non_neg_integer,
          transcript: non_neg_integer,
          blobs: non_neg_integer,
          blobs_missing: non_neg_integer,
          blobs_failed: non_neg_integer,
          ms: non_neg_integer
        }

  @doc """
  Options: `blob_src` (default `<dir of hub_db>/blobs`), `blobs: false` to skip blobs,
  `refresh_transcript: true` to reread and upsert every transcript row (including
  edits to existing rowids), `log: true` for progress lines.
  """
  @spec run(Path.t(), GenServer.server(), keyword) :: {:ok, stats} | {:error, term}
  def run(hub_db, store \\ EventStore, opts \\ []) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, src} <- Sqlite3.open(hub_db, mode: :readonly) do
      try do
        st = %{src: src, store: store, log: opts[:log] || false, blobs_dir: opts[:blobs_dir]}

        with {:ok, ev} <- events(st),
             {:ok, tr} <- transcript(st, opts),
             {:ok, bl} <- blobs(st, opts),
             :ok <- ingest(st) do
          {:ok,
           ev
           |> Map.merge(tr)
           |> Map.merge(bl)
           |> Map.put(:ms, System.monotonic_time(:millisecond) - t0)}
        end
      after
        Sqlite3.close(src)
      end
    end
  end

  # Use the source event log, not the filtered import: a dropped event still occupied
  # an ext sequence. TS `gaps` are already declared intervals, not pending receipts.
  defp ingest(st) do
    exists = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'topic_ingest'"

    case Sql.all(st.src, exists) do
      {:ok, []} -> :ok
      {:ok, [[1]]} -> seed_ingest(st)
      error -> error
    end
  end

  defp seed_ingest(st) do
    query = """
    SELECT i.topic, i.contiguous_high, i.max_seen, e.seq
    FROM topic_ingest AS i
    LEFT JOIN events AS e ON e.topic = i.topic AND e.seq > i.contiguous_high AND e.origin = 'ext'
    WHERE i.topic IS NOT NULL
    ORDER BY i.topic
    """

    with {:ok, rows} <- Sql.all(st.src, query) do
      rows
      |> Enum.chunk_by(&hd/1)
      |> Enum.reduce_while(:ok, fn [[topic, ch, max_seen, _] | _] = receipts, :ok ->
        above = for [_, _, _, seq] <- receipts, is_integer(seq), into: MapSet.new(), do: seq
        # A BEAM monotonic timestamp cannot be transferred across VMs. The next ext
        # event starts the timer for any remaining gap.
        cursor = %Ingest{ch: ch, max_seen: max_seen, above: above}

        result =
          case EventStore.last_seq(st.store, topic) do
            seq when is_integer(seq) ->
              EventStore.checkpoint_put(st.store, "ingest:" <> topic, seq, cursor, 120_000)

            error ->
              error
          end

        case result do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    end
  end

  # ------------------------------------------------------------------ events

  defp events(st) do
    from = last(st, "import.events")
    dropped = MapSet.new(Polianka.Protocol.Generated.dropped_events())

    {:ok, keep} =
      Sql.all(st.src, "SELECT max(rowid) FROM events WHERE type = 'node.snapshot' GROUP BY node")

    keep = MapSet.new(keep, fn [r] -> r end)
    acc = %{events: 0, skipped_dropped: 0, skipped_snapshots: 0}
    loop_events(st, from, dropped, keep, acc)
  end

  defp loop_events(st, from, dropped, keep, acc) do
    q = """
    SELECT rowid, id, topic, seq, node, gen, ts, received_at, type, class, takeaway, origin, payload
    FROM events WHERE rowid > ?1 ORDER BY rowid LIMIT #{@batch}
    """

    case Sql.all(st.src, q, [from]) do
      {:ok, []} ->
        {:ok, acc}

      {:ok, rows} ->
        last_rowid = rows |> List.last() |> hd()

        {evs, acc} =
          Enum.reduce(rows, {[], acc}, fn [rowid, id, topic, seq, node, gen, ts, rat, type, class, take, origin, payload], {evs, acc} ->
            cond do
              MapSet.member?(dropped, type) ->
                {evs, %{acc | skipped_dropped: acc.skipped_dropped + 1}}

              type == "node.snapshot" and not MapSet.member?(keep, rowid) ->
                {evs, %{acc | skipped_snapshots: acc.skipped_snapshots + 1}}

              true ->
                ev = %{
                  "rowid" => rowid,
                  "id" => id,
                  "topic" => topic,
                  # store numbers every event: hub `seq` is the ext's own counter (kept in ext_seq)
                  "seq" => nil,
                  "node" => node,
                  "gen" => gen,
                  "ts" => ts,
                  "received_at" => rat,
                  "type" => type,
                  "class" => class,
                  "takeaway" => take,
                  "origin" => origin,
                  "v" => Polianka.Protocol.Upcast.current_version(),
                  "payload" => upcast(type, payload),
                  # the TS hub stored the ext's own per-topic number as `seq` (hub rows: NULL)
                  "ext_seq" => if(origin == "ext" and is_integer(seq), do: seq)
                }

                {[ev | evs], %{acc | events: acc.events + 1}}
            end
          end)

        with {:ok, _} <- EventStore.append_raw(st.store, Enum.reverse(evs), [{"import.events", last_rowid}], 120_000) do
          if st.log, do: Logger.info("import events: rowid #{last_rowid}, #{acc.events} kept")
          loop_events(st, last_rowid, dropped, keep, acc)
        end

      e ->
        e
    end
  end

  defp upcast(type, payload) when is_binary(payload) do
    case JSON.decode(payload) do
      {:ok, p} when is_map(p) ->
        up = Polianka.Protocol.Upcast.upcast(type, p, 1)
        if up == p, do: payload, else: JSON.encode!(up)

      _ ->
        payload
    end
  end

  defp upcast(_type, nil), do: "{}"

  # -------------------------------------------------------------- transcript

  defp transcript(st, opts) do
    if table?(st.src, "transcript_entries") do
      refresh? = opts[:refresh_transcript] == true
      from = if refresh?, do: 0, else: last(st, "import.transcript")
      loop_transcript(st, from, 0, refresh?)
    else
      {:ok, %{transcript: 0}}
    end
  end

  defp loop_transcript(st, from, n, refresh?) do
    q = """
    SELECT rowid, node, entry_id, ord, ts, kind, role, body
    FROM transcript_entries WHERE rowid > ?1 ORDER BY rowid LIMIT #{@batch}
    """

    case Sql.all(st.src, q, [from]) do
      {:ok, []} ->
        with :ok <- if(refresh?, do: save_transcript_cursor(st, from), else: :ok),
             do: {:ok, %{transcript: n}}

      {:ok, rows} ->
        last_rowid = rows |> List.last() |> hd()

        ents =
          Enum.map(rows, fn [_, node, entry_id, ord, ts, kind, role, body] ->
            body =
              case body && JSON.decode(body) do
                {:ok, b} -> b
                _ -> body
              end

            data = %{"node" => node, "entry_id" => entry_id, "ord" => ord, "ts" => ts, "kind" => kind, "role" => role, "body" => body}
            {"transcript_entry", "#{node}/#{entry_id}", node, data}
          end)

        # Normal imports resume at a batch boundary. Refreshes restart the full scan.
        with :ok <- EventStore.entity_put_many(st.store, ents, 120_000),
             :ok <- if(refresh?, do: :ok, else: save_transcript_cursor(st, last_rowid)) do
          loop_transcript(st, last_rowid, n + length(rows), refresh?)
        end

      e ->
        e
    end
  end

  defp save_transcript_cursor(st, rowid),
    do: EventStore.meta_put(st.store, "import.transcript", rowid, 120_000)

  # ------------------------------------------------------------------- blobs

  defp blobs(st, opts) do
    if opts[:blobs] == false or not table?(st.src, "blobs") do
      {:ok, %{blobs: 0, blobs_missing: 0, blobs_failed: 0}}
    else
      {:ok, src_path} = Sql.one(st.src, "SELECT file FROM pragma_database_list WHERE name = 'main'")
      src_dir = opts[:blob_src] || Path.join(Path.dirname(src_path), "blobs")
      loop_blobs(st, src_dir, last(st, "import.blobs"), %{blobs: 0, blobs_missing: 0, blobs_failed: 0})
    end
  end

  defp loop_blobs(st, src_dir, from, acc) do
    q = """
    SELECT rowid, sha256, mime, origin, created_at FROM blobs
    WHERE rowid > ?1 AND state = 'complete' ORDER BY rowid LIMIT 200
    """

    case Sql.all(st.src, q, [from]) do
      {:ok, []} ->
        {:ok, acc}

      {:ok, rows} ->
        {acc, dirs} =
          Enum.reduce(rows, {acc, MapSet.new()}, fn [_, sha, mime, origin, created], {acc, dirs} ->
            file = Path.join([src_dir, String.slice(sha, 0, 2), String.slice(sha, 2, 2), sha])

            case File.read(file) do
              {:ok, bytes} ->
                opts = [store: st.store, mime: mime, origin: origin || "ext", created_at: created, dir_sync: :defer]

                case Polianka.Blobs.put_hashed(sha, bytes, opts) do
                  {:ok, _} ->
                    {%{acc | blobs: acc.blobs + 1}, MapSet.put(dirs, Path.dirname(Polianka.Blobs.path(blobs_dir(st), sha)))}

                  e ->
                    Logger.warning("import blob #{sha}: #{inspect(e)}")
                    {%{acc | blobs_failed: acc.blobs_failed + 1}, dirs}
                end

              {:error, _} ->
                {%{acc | blobs_missing: acc.blobs_missing + 1}, dirs}
            end
          end)

        last_rowid = rows |> List.last() |> hd()

        # the blob files' directory entries are durable before the progress mark moves
        with :ok <- Polianka.EventStore.Fsync.sync_dirs(MapSet.to_list(dirs)),
             :ok <- EventStore.meta_put(st.store, "import.blobs", last_rowid, 120_000),
             do: loop_blobs(st, src_dir, last_rowid, acc)

      e ->
        e
    end
  end

  # ----------------------------------------------------------------- helpers

  defp blobs_dir(st) do
    case st[:blobs_dir] do
      nil -> EventStore.info(st.store).blobs_dir
      d -> d
    end
  end

  defp last(st, key) do
    case EventStore.meta_get(st.store, key) do
      {:ok, v} when is_binary(v) -> String.to_integer(v)
      {:ok, v} when is_integer(v) -> v
      _ -> 0
    end
  end

  defp table?(db, name) do
    match?({:ok, [_ | _]}, Sql.all(db, "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1", [name]))
  end
end
