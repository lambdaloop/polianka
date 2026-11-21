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
  """
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.Sql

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
  `log: true` for progress lines.
  """
  @spec run(Path.t(), GenServer.server(), keyword) :: {:ok, stats} | {:error, term}
  def run(hub_db, store \\ EventStore, opts \\ []) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, src} <- Sqlite3.open(hub_db, mode: :readonly) do
      try do
        st = %{src: src, store: store, log: opts[:log] || false, blobs_dir: opts[:blobs_dir]}

        with {:ok, ev} <- events(st),
             {:ok, tr} <- transcript(st),
             {:ok, bl} <- blobs(st, opts) do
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

  defp transcript(st) do
    if table?(st.src, "transcript_entries"),
      do: loop_transcript(st, last(st, "import.transcript"), 0),
      else: {:ok, %{transcript: 0}}
  end

  defp loop_transcript(st, from, n) do
    q = """
    SELECT rowid, node, entry_id, ord, ts, kind, role, body
    FROM transcript_entries WHERE rowid > ?1 ORDER BY rowid LIMIT #{@batch}
    """

    case Sql.all(st.src, q, [from]) do
      {:ok, []} ->
        {:ok, %{transcript: n}}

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

        # entity puts are upserts, so a crash between these two calls only redoes one batch
        with :ok <- EventStore.entity_put_many(st.store, ents, 120_000),
             :ok <- EventStore.meta_put(st.store, "import.transcript", last_rowid, 120_000) do
          loop_transcript(st, last_rowid, n + length(rows))
        end

      e ->
        e
    end
  end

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
