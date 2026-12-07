defmodule Polianka.EventStore.Commit do
  @moduledoc """
  The group commit of `Polianka.EventStore` (pure functions over the writer's state map): one transaction for
  the queued requests, each under its own SAVEPOINT, lease fencing and the read-only (`:full`) mode.
  """
  require Logger
  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.{Compact, Disk, Insert, Reencode, Sql}

  @doc "Commit the queued requests in one transaction and answer their callers; returns the new state."
  def flush(%{queue: []} = st), do: st
  def flush(%{fenced: true} = st), do: st

  def flush(st) do
    batch = Enum.reverse(st.queue)
    st = %{st | queue: [], qn: 0}
    t0 = System.monotonic_time(:microsecond)
    result = transact(st, batch)
    us = System.monotonic_time(:microsecond) - t0
    :telemetry.execute([:polianka, :store, :commit], %{us: us, reqs: length(batch)}, %{})
    note_slow(us, batch, result)
    settle(st, batch, result)
  end

  # a group commit over `store_slow_flush_ms` is a line in slow.log (the `:commit` kind only starts at 500 ms)
  defp note_slow(us, batch, result) do
    if us / 1000 >= Polianka.Config.get(:store_slow_flush_ms) do
      Polianka.SlowLog.note(:store_flush, us / 1000, %{
        reqs: length(batch),
        weight: Enum.sum_by(batch, fn {req, _} -> EventStore.request_weight(req) end),
        result: if(match?({:ok, _, _}, result), do: :ok, else: :failed)
      })
    end

    :ok
  end

  @doc "GenServer return after a flush: stop when the lease was lost, else continue."
  def flushed(%{fenced: true} = st), do: {:stop, {:lease_lost, st.fenced_by}, st}
  def flushed(st), do: {:noreply, st}

  defp transact(st, batch) do
    with :ok <- Sqlite3.execute(st.db, "BEGIN IMMEDIATE") do
      with :ok <- check_mine(st),
           :ok <- injected_disk_fault(),
           {:ok, seqs, replies} <- run_batch(st, batch),
           :ok <- Sqlite3.execute(st.db, "COMMIT") do
        {:ok, seqs, replies}
      else
        e ->
          Sqlite3.execute(st.db, "ROLLBACK")
          e
      end
    end
  end

  defp settle(st, _batch, {:ok, seqs, replies}) do
    Enum.each(replies, fn {from, r} -> GenServer.reply(from, r) end)
    %{st | seqs: seqs}
  end

  defp settle(st, batch, {:error, :lease_lost}) do
    Enum.each(batch, fn {_, from} -> GenServer.reply(from, {:error, :lease_lost}) end)
    fence(st)
  end

  defp settle(st, batch, {:error, why}) do
    kind = classify(why)
    Logger.error("event store commit failed: #{inspect(why)}")
    Polianka.Counters.fallback(:store_commit_failed, why)
    # mode + banner first, so a caller that sees {:error, :full} also sees the banner
    st = if kind, do: go_full(st, kind, why), else: st
    Enum.each(batch, fn {_, from} -> GenServer.reply(from, {:error, if(kind, do: :full, else: why)}) end)
    st
  end

  # fault injection for tests (test/fault): `Polianka.Config.put_test(:test_disk_writer, fn -> {:error, why} end)`
  # makes every group commit fail as a disk write would; unset in production
  defp injected_disk_fault do
    case Polianka.Config.get(:test_disk_writer) do
      f when is_function(f, 0) -> f.()
      _ -> :ok
    end
  end

  defp check_mine(st) do
    case Sql.row(st.db, st.stmts.mine, [st.boot]) do
      {:ok, [1]} -> :ok
      {:ok, _} -> {:error, :lease_lost}
      e -> e
    end
  end

  # Each request under its own savepoint: a request error rolls back that request only.
  # FULL / IOERR abort the whole transaction (nothing else will fit either).
  defp run_batch(st, batch) do
    Enum.reduce_while(batch, {:ok, st.seqs, %{}, []}, fn {req, from}, {:ok, seqs, ids, replies} ->
      :ok = Sqlite3.execute(st.db, "SAVEPOINT r")

      res =
        try do
          apply_req(st, req, seqs, ids)
        rescue
          e -> {:error, {:exception, Exception.message(e)}}
        end

      case res do
        {:ok, reply, seqs2, ids2} ->
          Sqlite3.execute(st.db, "RELEASE r")
          {:cont, {:ok, seqs2, ids2, [{from, reply} | replies]}}

        {:error, why} = e ->
          if classify(why) do
            {:halt, e}
          else
            Sqlite3.execute(st.db, "ROLLBACK TO r")
            Sqlite3.execute(st.db, "RELEASE r")
            Logger.warning("event store: request failed alone: #{inspect(why)}")
            {:cont, {:ok, seqs, ids, [{from, e} | replies]}}
          end
      end
    end)
    |> case do
      {:ok, seqs, _ids, replies} -> {:ok, seqs, replies}
      e -> e
    end
  end

  def classify(why) do
    cond do
      Sql.full?(why) -> :full
      Sql.ioerr?(why) -> :ioerr
      true -> nil
    end
  end

  def go_full(st, kind, why) do
    Polianka.Metrics.event("store", :full, "#{st.path}: #{inspect(why)}")

    msg =
      case kind do
        :ioerr -> "Event store I/O error (#{why}; on NFS often out of space or quota): read-only until a write succeeds"
        _ -> "Event store is full (SQLITE_FULL): read-only until space is freed"
      end

    EventStore.put_term(st, :banner, msg)
    st = %{st | mode: :full}
    if st.disk.task, do: st, else: Disk.start(st, nil)
  end

  def fence(st) do
    holder =
      case Sql.all(st.db, "SELECT host, os_pid, boot, since FROM lease") do
        {:ok, [[h, p, b, s]]} -> "#{h} pid #{p} boot #{b} since #{s}"
        _ -> "nobody"
      end

    Logger.error("event store #{st.path}: lease lost (now held by #{holder}); stopping all writes")
    EventStore.put_term(st, :banner, "Event store lease lost to #{holder}: this core stopped writing")
    Polianka.Metrics.event("store", :lease_lost, holder)
    Enum.each(st.queue, fn {_, from} -> GenServer.reply(from, {:error, :lease_lost}) end)
    Map.merge(st, %{fenced: true, fenced_by: holder, queue: [], qn: 0})
  end

  defp apply_req(st, {:append, topic, events}, seqs, ids) do
    with {:ok, acc, seqs, ids} <- insert_all(st, events, {topic, false, false}, seqs, ids),
         do: {:ok, {:ok, acc}, seqs, ids}
  end

  defp apply_req(st, {:raw, events, meta, renumber}, seqs, ids) do
    with {:ok, acc, seqs, ids} <- insert_all(st, events, {nil, true, renumber}, seqs, ids),
         :ok <- each_ok(meta, fn {k, v} -> Sql.run(st.db, st.stmts.meta, [k, to_string(v)]) end) do
      {:ok, {:ok, acc}, seqs, ids}
    end
  end

  defp apply_req(st, {:append_ent, topic, events, rows}, seqs, ids) do
    with {:ok, reply, seqs, ids} <- apply_req(st, {:append, topic, events}, seqs, ids),
         {:ok, :ok, seqs, ids} <- apply_req(st, {:entities, rows}, seqs, ids),
         do: {:ok, reply, seqs, ids}
  end

  defp apply_req(st, {:entities, rows}, seqs, ids) do
    with :ok <- write_entities(st, rows), do: {:ok, :ok, seqs, ids}
  end

  defp apply_req(st, {:checkpoint, topic, seq, bin}, seqs, ids) do
    with :ok <- Sql.run(st.db, st.stmts.ckpt, [topic, seq, {:blob, bin}, EventStore.now_ms()]),
         do: {:ok, :ok, seqs, ids}
  end

  defp apply_req(st, {:quarantine, topic, from_seq, into}, seqs, ids) do
    with {:ok, n} <- quarantine(st, topic, from_seq, into), do: {:ok, {:ok, n}, Map.drop(seqs, [topic, into]), ids}
  end

  defp apply_req(st, {:rows, op, rowids}, seqs, ids) do
    with {:ok, n} <- rows_op(st.db, op, rowids), do: {:ok, {:ok, n}, seqs, ids}
  end

  # A rejected record write is a reply, not a failed commit: Records.Sql checks every op before it writes any.
  defp apply_req(st, {:records, writer, ops}, seqs, ids) do
    {:ok, Polianka.Records.Sql.apply_ops(st.db, writer, ops, EventStore.now_ms()), seqs, ids}
  end

  defp apply_req(st, {:blob, r}, seqs, ids) do
    with :ok <- Sql.run(st.db, st.stmts.blob, blob_params(r)), do: {:ok, :ok, seqs, ids}
  end

  # Move the events of `topic` from `from_seq` up into the topic `into`, their ids prefixed with `stray~` (an id is
  # unique store-wide, and the originals are re-sent from elsewhere under the same id; moved a second time:
  # `~rowid` more). They keep their seq unless `into` already holds seqs from an earlier move: then they go above
  # them (a topic's seq is unique). The writer's last-seq cache of both topics is dropped and a checkpoint at or
  # above `from_seq` goes with them.
  defp quarantine(st, topic, from_seq, into) do
    with {:ok, [[n]]} <-
           Sql.all(st.db, "SELECT count(*) FROM events WHERE topic = ?1 AND seq >= ?2", [topic, from_seq]),
         {:ok, [[top]]} <- Sql.all(st.db, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [into]),
         {:ok, _} <-
           Sql.all(
             st.db,
             """
             UPDATE events SET topic = ?3, seq = seq + ?4,
               id = 'stray~' || id || CASE WHEN EXISTS (SELECT 1 FROM events o WHERE o.id = 'stray~' || events.id)
                                           THEN '~' || rowid ELSE '' END
             WHERE topic = ?1 AND seq >= ?2
             """,
             [topic, from_seq, into, max(top - from_seq + 1, 0)]
           ),
         {:ok, _} <- Sql.all(st.db, "DELETE FROM checkpoints WHERE topic = ?1 AND seq >= ?2", [topic, from_seq]) do
      {:ok, n}
    end
  end

  defp write_entities(st, rows) do
    now = EventStore.now_ms()

    each_ok(rows, fn
      {k, id, _t, nil} -> Sql.run(st.db, st.stmts.ent_del, [k, id])
      {k, id, t, json} -> Sql.run(st.db, st.stmts.ent_put, [k, id, t, json, now])
    end)
  end

  defp blob_params(r),
    do: [r.sha256, r.bytes, r.stored_bytes, r[:mime], r[:origin] || "elixir", r[:created_at] || EventStore.now_iso()]

  defp rows_op(db, :reencode, rowids), do: Reencode.apply(db, rowids)
  defp rows_op(db, :delete_superseded, rowids), do: Compact.delete(db, rowids)

  defp insert_all(st, events, {topic, raw?, renumber}, seqs, ids) do
    Enum.reduce_while(events, {:ok, [], seqs, ids}, fn ev, {:ok, acc, seqs, ids} ->
      ev = if topic, do: Map.put(ev, "topic", topic), else: ev

      case insert_event(st, ev, raw?, renumber, seqs, ids) do
        {:ok, seq, seqs, ids} -> {:cont, {:ok, [seq | acc], seqs, ids}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, acc, seqs, ids} -> {:ok, Enum.reverse(acc), seqs, ids}
      e -> e
    end
  end

  defp each_ok(list, fun) do
    Enum.reduce_while(list, :ok, fn x, :ok ->
      case fun.(x) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp insert_event(st, ev, raw?, renumber, seqs, ids) do
    id = ev["id"] || EventStore.new_id()

    case Map.fetch(ids, id) do
      {:ok, seq} ->
        {:ok, seq, seqs, ids}

      :error ->
        case Sql.row(st.db, st.stmts.by_id, [id]) do
          {:ok, [seq]} ->
            {:ok, seq, seqs, Map.put(ids, id, seq)}

          {:ok, nil} ->
            case Insert.status_dedupe(ev, raw?, seqs) do
              # a dropped repeat is not stored, so it has no seq: the marker keeps callers from
              # treating the previous event's seq as this one (announce / fold would replay it twice)
              {:dup, seqs} ->
                {:ok, :deduped, seqs, ids}

              {:keep, seqs} ->
                insert_new(st, ev, id, {raw?, renumber}, seqs, ids)
            end

          e ->
            e
        end
    end
  end

  defp insert_new(st, ev, id, mode, seqs, ids) do
    topic = ev["topic"]
    {last, seqs} = last_seq(st, seqs, topic)

    with {:ok, seq, rowid} <- Insert.place(ev, last, mode) do
      with :ok <- Sql.run(st.db, st.stmts.ins, Insert.params(ev, id, seq, rowid)),
           do: {:ok, seq, Map.put(seqs, topic, max(seq, last)), Map.put(ids, id, seq)}
    end
  end

  defp last_seq(st, seqs, topic) do
    case seqs do
      %{^topic => n} ->
        {n, seqs}

      _ ->
        {:ok, [n]} = Sql.row(st.db, st.stmts.max_seq, [topic])
        {n, Map.put(seqs, topic, n)}
    end
  end
end
