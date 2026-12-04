defmodule Polianka.Migrate.RollbackUse do
  @moduledoc """
  Rollback of a window that is `done`: the topic nodes ran, so the live side has to take back what only they hold.
  The steps are the window's (a catalog row `rolling_back`, a fault point before and after each, one journal) and
  every one can be run again after a crash:

    * `freeze/1`: the hub is frozen again (starts refuse, the inbox clock stops).
    * `stop/1`: every node is asked to stop through its cli.sock (`bin/polianka-node stop`, never a signal) and
      must answer `down`. Daemons keep running; the next pjcode adopts them.
    * `catch_up/1`: the hub replica must hold every event of every `topic.db`. It waits for the link's acks, then
      reads what is still missing from `topic.db` itself (same `Replica.apply/3` path, so order and ids are kept).
    * `restore/1`: blobs the nodes created are checked (sha256 of the stored bytes) and hardlinked into the hub's
      blobs dir with an index row; the topic's runtime rows go back to the live runtime; commands still waiting in
      the inbox stay (listed in the journal with their ids); topic dirs of topics the window did not move are
      listed (a topic created on a node while offline).
    * `flip/1`: ONE catalog transaction gives every owner back to `live`; the marks and the registry go; each topic
      dir is renamed to `<id>.used-<epoch>` (never deleted); the hub thaws.

  A failed step leaves the row `rolling_back` and the hub frozen: fix the cause and run `rollback` again.
  """
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.{Reader, Sql}
  alias Polianka.Migrate.{Export, Fault, Freeze, Journal, Rollback, RuntimeRows, Smoke}
  alias Polianka.Topic.Export.{Blobs, Verify}
  alias Polianka.TopicLink.{Catalog, Inbox, Replica}

  @page 250
  @globals ~w(policy runtimes autonomy session_index)
  @event_sql "SELECT #{Enum.join(Sql.event_cols(), ", ")} FROM events WHERE topic = ?1 AND seq > ?2 ORDER BY seq LIMIT #{@page}"

  def freeze(ctx) do
    row = Catalog.window_get(ctx.store) || %{}
    row = row |> Map.put("phase", "rollback") |> Map.put("since_ms", System.os_time(:millisecond))

    with :ok <- Freeze.freeze(ctx.store, ctx.epoch, row, "rolling_back"),
         do: Journal.event(ctx.j, :rollback, nil, "hub frozen for the rollback")
  end

  def stop(ctx) do
    o = Export.opts(ctx)

    each(ctx.live.topics(), fn t ->
      with :ok <- Fault.hit("topic:r_stop:#{t}"),
           {:ok, _} <- Smoke.node_cmd(o, ["stop", t]),
           :ok <- until(fn -> down?(o, t) end, o.stop_ms, o.poll_ms) do
        Journal.event(ctx.j, :rollback, t, "node stopped")
      else
        :timeout -> {:error, {:node_still_up, t}}
        {:error, e} -> {:error, {:stop, t, e}}
      end
    end)
  end

  def catch_up(ctx) do
    o = Export.opts(ctx)

    each(ctx.live.topics(), fn t ->
      case Rollback.head(o, t) do
        head when is_integer(head) -> hold(ctx, o, t, head)
        _ -> {:error, {:no_topic_db, t}}
      end
    end)
  end

  # wait for the link's acks, then fetch what is still missing from topic.db itself
  defp hold(ctx, o, t, head) do
    until(fn -> Reader.last_seq(o.store, t) >= head end, o.ack_ms, o.poll_ms)

    with :ok <- import_missing(o, t, head) do
      Journal.event(ctx.j, :rollback, t, "the hub replica holds #{head} event(s)", %{"head_seq" => head})
    end
  end

  def restore(ctx) do
    o = Export.opts(ctx)
    topics = ctx.live.topics()
    heads = Map.new((Catalog.window_get(ctx.store) || %{})["topics"] || %{}, fn {t, v} -> {t, v["head_seq"] || 0} end)

    with :ok <-
           each(topics, fn t ->
             with :ok <- Fault.hit("topic:r_restore:#{t}"),
                  {:ok, n} <- restore_blobs(o, t, heads[t] || 0),
                  :ok <- restore_rows(ctx, o, t) do
               Journal.event(ctx.j, :rollback, t, "runtime rows restored, #{n} blob(s) checked", %{"blobs" => n})
             end
           end) do
      list_pending(ctx, o, topics)
      list_strays(ctx, o, topics)
    end
  end

  def flip(ctx) do
    topics = ctx.live.topics()

    with :ok <- Rollback.flip_back(Export.opts(ctx), topics, true),
         do: Journal.event(ctx.j, :rollback, nil, "every owner is live again, the hub is thawed")
  end

  # -- node

  defp down?(o, topic), do: match?({:error, _}, Smoke.node_cmd(o, ["status", topic]))

  # -- the replica

  defp import_missing(o, topic, head) do
    {:ok, db} = Sqlite3.open(Path.join([o.topics_dir, topic, "topic.db"]), mode: :readonly)

    try do
      page(o, db, topic, head)
    after
      Sqlite3.close(db)
    end
  end

  defp page(o, db, topic, head) do
    pos = Reader.last_seq(o.store, topic)

    if pos >= head do
      :ok
    else
      events = db |> Verify.rows(@event_sql, [topic, pos]) |> Enum.map(&Reader.decode/1)

      case Replica.apply(o.store, topic, events) do
        {:ok, new, _} when new > pos -> page(o, db, topic, head)
        other -> {:error, {:replica, topic, other}}
      end
    end
  end

  # -- blobs (R2)

  defp restore_blobs(o, topic, since) do
    src = Path.join([o.topics_dir, topic, "blobs"])
    shas = o.store |> new_events(topic, since, []) |> Enum.uniq()

    Enum.reduce_while(shas, {:ok, 0}, fn sha, {:ok, n} ->
      case restore_blob(o, src, sha) do
        :ok -> {:cont, {:ok, n + 1}}
        {:error, e} -> {:halt, {:error, {:blob, topic, e}}}
      end
    end)
  end

  defp new_events(store, topic, after_seq, acc) do
    case EventStore.read(store, topic, after_seq, 500) do
      {:ok, []} ->
        acc

      {:ok, evs} ->
        acc = acc ++ Enum.flat_map(evs, &Blobs.refs(JSON.encode!(&1["payload"])))
        if length(evs) < 500, do: acc, else: new_events(store, topic, List.last(evs)["seq"], acc)

      _ ->
        acc
    end
  end

  defp restore_blob(o, src, sha) do
    from = Polianka.Blobs.path(src, sha)

    with :ok <- if(File.regular?(Polianka.Blobs.path(o.blobs_dir, sha)), do: :ok, else: check(from, sha)),
         result when result in [:ok, :exists] <- Blobs.put(src, o.blobs_dir, sha),
         :ok <- index(o, from, sha, result) do
      :ok
    else
      {:error, _} = e -> e
    end
  end

  # the stored bytes must hash to the name of the blob
  defp check(path, sha) do
    with {:ok, z} <- File.read(path),
         ^sha <- :crypto.hash(:sha256, EventStore.unzstd(z)) |> Base.encode16(case: :lower) do
      :ok
    else
      {:error, _} -> {:error, {:missing_blob, sha}}
      _ -> {:error, {:blob_corrupt, sha}}
    end
  end

  defp index(_o, _from, _sha, :exists), do: :ok

  defp index(o, from, sha, :ok) do
    {:ok, z} = File.read(from)

    EventStore.blob_index(o.store, %{
      sha256: sha,
      bytes: byte_size(EventStore.unzstd(z)),
      stored_bytes: byte_size(z),
      mime: nil,
      origin: "topic_node",
      created_at: DateTime.to_iso8601(DateTime.utc_now())
    })
  end

  # -- runtime rows (R3)

  defp restore_rows(ctx, o, topic) do
    scan = RuntimeRows.scan(Path.join([o.topics_dir, topic, "runtime.db"]), [topic])
    %{pairs: pairs, applied: applied} = scan.topics[topic]

    sessions = for {"s:" <> sid, row} <- pairs, do: Map.put_new(row, "id", sid)
    rest = for {k, _} = p <- pairs, not String.starts_with?(k, "s:"), k not in @globals, do: p
    ctx.live.restore_rows(topic, %{sessions: sessions, pairs: rest, applied: applied})
  end

  # -- what stays and what is listed

  defp list_pending(ctx, o, topics) do
    for t <- topics, [_ | _] = open <- [Inbox.pending(o.store, t)] do
      ids = Enum.map(open, & &1["id"])

      Journal.event(ctx.j, :rollback, t, "#{length(ids)} command(s) wait in the inbox: #{Enum.join(ids, ", ")}", %{
        "ids" => ids
      })
    end
  end

  defp list_strays(ctx, o, topics) do
    for id <- list_dirs(o.topics_dir), id not in topics, File.regular?(Path.join([o.topics_dir, id, "topic.db"])) do
      Journal.event(ctx.j, :rollback, id, "topic dir not moved by the window (created on its node?): kept as it is")
    end

    :ok
  end

  defp list_dirs(dir) do
    case File.ls(dir) do
      {:ok, names} -> Enum.filter(names, &File.dir?(Path.join(dir, &1)))
      _ -> []
    end
  end

  # -- helpers

  defp each(list, fun) do
    Enum.reduce_while(list, :ok, fn x, :ok ->
      case fun.(x) do
        :ok -> {:cont, :ok}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  @doc false
  def until(fun, budget_ms, poll_ms) do
    deadline = System.monotonic_time(:millisecond) + budget_ms

    Stream.repeatedly(fn ->
      cond do
        fun.() ->
          :ok

        System.monotonic_time(:millisecond) >= deadline ->
          :timeout

        true ->
          receive do
          after
            poll_ms -> :again
          end
      end
    end)
    |> Enum.find(&(&1 != :again))
  end
end
