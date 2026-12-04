defmodule Polianka.Topic.Restore do
  @moduledoc """
  A topic server's start: the projection checkpoint, the replay of the events after it, and folding one event into
  the server's state (projection, command log, ingest ack, host). Also the periodic checkpoint write.
  Moved out of Polianka.Topic.Server; every function takes the server's state map.
  """
  require Logger

  alias Polianka.Commands.Shadow
  alias Polianka.Topic.{Effects, Ingest, Tables, TableSync, Write}

  @checkpoint_every 200
  @checkpoint_retry 50

  # vsn 3 -> 4: the projection's tables moved from the process heap (maps in `st.proj`) into the topic's ETS table
  # (`Tables`), and the per-topic rows cache (a pdict ETS registered under {:topic_ets, topic}) is gone.
  def store_backed(%{topic: topic, proj: %{tables: tabs} = proj} = st) when is_map(tabs) and not is_struct(tabs) do
    TableSync.drop_rows_cache(topic)
    tid = reset_tables(topic)
    proj = TableSync.import_map(topic, tid, proj)
    Tables.ready(topic, Map.get(st, :seq) || 0)
    %{st | proj: proj}
  end

  def store_backed(%{topic: topic} = st) do
    TableSync.drop_rows_cache(topic)
    Process.put(:tables_ref, Tables.watch())
    st
  end

  # The rows live in the owner's ETS table: when the owner goes this server holds a handle on a deleted table, so it
  # watches the owner, stops and is started again from checkpoint + store.
  defp reset_tables(topic), do: Tables.reset(topic) |> tap(fn _ -> Process.put(:tables_ref, Tables.watch()) end)

  def restore(st) do
    Process.put(:unmerged, unmerged(st))
    tid = reset_tables(st.topic)
    {seq, term, proj} = load_checkpoint(st, tid)
    st = st |> from_checkpoint(seq, term, proj) |> replay_tables(seq) |> load_ingest()
    # a long replay is saved at once: the next start reads it instead of replaying the same events again
    # (a topic without a checkpoint replayed its whole history on every boot)
    if st.seq - seq >= @checkpoint_every, do: checkpoint(st), else: st
  end

  defp from_checkpoint(st, seq, term, proj) do
    st = %{
      st
      | seq: seq,
        proj: proj,
        ingest: Map.get(term, :ingest) || Ingest.new(),
        host: Map.get(term, :host),
        native: Map.get(term, :native),
        deleted: Map.get(term, :deleted, false),
        commands: Map.get(term, :commands, %{})
    }

    %{st | proj: st.proj |> Polianka.Projection.MessageStatus.backfill(st.commands) |> TableSync.flush(st.topic)}
  end

  defp replay_tables(st, seq) do
    from = st.seq
    st = replay(st, seq)
    # the rollups and topic_ingest were left for the end of the replay (see `fold/3`): one full pass now
    st = if st.seq > from, do: %{st | proj: TableSync.finish_replay(st.proj, st.topic, st.seq)}, else: st
    st = tap(st, &TableSync.publish_config(&1.topic, &1.proj))
    # the tables now are the projection at st.seq: readers may use them, pages reload
    Tables.ready(st.topic, st.seq)
    TableSync.announce_all(st.topic, st.seq)
    # a topic server coming up (e.g. an imported topic started on demand) adds/refreshes a home row
    Effects.topics_changed()
    st
  end

  # ext_seq is not a store column: the ack state has its own small checkpoint row, written per ext batch
  defp load_ingest(st) do
    case safe(fn -> st.store.checkpoint_get(st.store_name, ingest_key(st.topic)) end) do
      {_, %Ingest{} = ing} -> %{st | ingest: ing}
      {_, ing} when is_map(ing) -> %{st | ingest: Map.merge(st.ingest, ing)}
      nil -> st
      e -> throw({:store_unavailable, e})
    end
  end

  defp ingest_key(topic), do: "ingest:" <> topic

  @doc "Store key of the topics merged into `topic` and then undone: their copied events are skipped on replay."
  def unmerged_key(topic), do: "unmerged:" <> topic

  defp unmerged(st) do
    case safe(fn -> st.store.checkpoint_get(st.store_name, unmerged_key(st.topic)) end) do
      {_, l} when is_list(l) -> l
      _ -> []
    end
  end

  @doc """
  Forget the projection and replay the whole stream (after a merge was undone: see `Polianka.Topic.Merge`). The
  checkpoint is reset first, so a crash during the replay starts from the stream again.
  """
  def rebuild(st) do
    safe(fn -> st.store.checkpoint_put(st.store_name, ckpt_key(st.topic), 0, %{}) end)
    restore(%{st | seq: 0, since_ckpt: 0})
  end

  # The projection checkpoint is `%{v: 2, aux, errors, tables: [{table, key, row}], ingest, host, ...}` under
  # `ckpt_key/1` (the rows go back into the topic's table). The key of vsn <= 3 (`%{proj: map, ...}` under the bare
  # topic) is still read when it is newer or the only one: an upgraded node imports it, a downgraded one wrote it.
  # The old key is never overwritten by this code, so a downgrade replays from where that checkpoint left off.
  # That is only safe while the events after the old checkpoint are still in the store: a downgrade after events were
  # compacted away replays a gap, so do not downgrade past a compaction. A bare-key row without a `:proj` map is no
  # checkpoint at all (replaying from its seq onto empty tables would lose every row before it): it is ignored.
  defp load_checkpoint(st, tid) do
    v2 = read_checkpoint(st, ckpt_key(st.topic))
    v1 = st |> read_checkpoint(st.topic) |> usable_v1()

    case {v2, v1} do
      {{s2, %{v: 2} = t}, {s1, _}} when s2 >= s1 ->
        from_v2(st, tid, s2, t)

      {{s2, %{v: 2} = t}, nil} ->
        from_v2(st, tid, s2, t)

      {_, {s1, t}} ->
        {s1, t, TableSync.import_map(st.topic, tid, t.proj)}

      {_, nil} ->
        {0, %{}, Polianka.Projection.new_store(tid)}
    end
  end

  defp usable_v1({_, %{proj: proj}} = ck) when is_map(proj), do: ck
  defp usable_v1(_), do: nil

  defp from_v2(st, tid, seq, t) do
    Tables.load(st.topic, t.tables)
    {seq, t, %{Polianka.Projection.new_store(tid) | aux: t.aux, errors: t.errors}}
  end

  defp read_checkpoint(st, key) do
    case safe(fn -> st.store.checkpoint_get(st.store_name, key) end) do
      {s, t} when is_integer(s) and is_map(t) -> {s, t}
      nil -> nil
      e -> throw({:store_unavailable, e})
    end
  end

  @doc "Checkpoint row of the projection of `topic` (the bare topic key is the one of vsn <= 3)."
  def ckpt_key(topic), do: "ckpt2:" <> topic

  defp replay(st, after_seq) do
    evs =
      case safe(fn -> st.store.read(st.store_name, st.topic, after_seq, 250) end) do
        {:ok, l} when is_list(l) -> l
        l when is_list(l) -> l
        e -> throw({:store_unavailable, e})
      end

    case evs do
      [] ->
        st

      _ ->
        st = Enum.reduce(evs, st, &fold(&1, &2, false))
        replay(st, st.seq)
    end
  end

  def fold(ev, st), do: fold(ev, st, true)

  # events copied in by a merge that was undone since: only the position moves on
  @doc "`finalize?: false` (restore replay, merge import): the rollups wait for `TableSync.finish_replay/3`."
  def fold(%{"payload" => %{"merged_from" => %{"topic" => b}}} = ev, st, finalize?) do
    if b in Process.get(:unmerged, []),
      do: %{st | seq: max(st.seq, ev["seq"] || st.seq)},
      else: fold_event(ev, st, finalize?)
  end

  def fold(ev, st, finalize?), do: fold_event(ev, st, finalize?)

  defp fold_event(ev, st, finalize?) do
    Polianka.Core.Indexes.note(st.topic, [ev])

    st = %{
      st
      | proj: TableSync.fold(st, ev, finalize?),
        seq: max(st.seq, ev["seq"] || st.seq),
        commands: fold_command(st.commands, ev)
    }

    case ev do
      %{"origin" => "ext", "ext_seq" => n} when is_integer(n) ->
        %{st | ingest: Ingest.note(st.ingest, n)}

      # a hello routes commands to the edge when it is native, otherwise the topic has no edge
      %{"type" => "topic.hello", "payload" => %{"host" => h} = p} ->
        if p["native"] == true,
          do: %{st | host: h, native: p["edge"] || h},
          else: %{st | host: h, native: nil}

      # tombstone (hub archive.py): the topic was deleted permanently; roots are refused with 4006
      %{"type" => "topic.deleted"} ->
        %{st | deleted: true}

      _ ->
        st
    end
  end

  # Store failures (timeouts under a busy writer, store restarting) are logged, not
  # swallowed: callers keep going with {:error, _} as before.
  def safe(f) do
    f.()
  rescue
    e ->
      Logger.error("topic store call raised: " <> Exception.format(:error, e, __STACKTRACE__))
      {:error, e}
  catch
    :exit, r ->
      Logger.warning("topic store call exited: #{inspect(r, limit: 5, printable_limit: 120)}")
      {:error, r}
  end

  # the command log is the record: commands fold from command.created / command.result, and the delivery of a
  # command (input.delivered, control.applied, the user row that carries its id) is recorded on it
  def fold_command(cmds, %{"type" => "input.delivered", "payload" => p}),
    do: put_delivered(cmds, p["cmd_id"] || p["cmd"], p)

  def fold_command(cmds, %{"type" => "control.applied", "payload" => p}),
    do: put_delivered(cmds, p["cmd"], Map.put(p, "applied", true))

  def fold_command(cmds, %{"type" => "user", "payload" => %{"cmd_id" => cid} = p}) when is_binary(cid),
    do: put_injected(cmds, cid, p)

  def fold_command(cmds, ev), do: Shadow.fold(cmds, ev)

  @waiting_hows ~w(queued restarting starting held)
  defp put_delivered(cmds, cid, p) when is_binary(cid) do
    case cmds[cid] do
      %{} = c ->
        # the user row can land before the edge's "queued" mark: injected is the later fact
        if get_in(c, ["delivered", "how"]) == "injected" and p["how"] in @waiting_hows and not is_map_key(p, "applied") do
          cmds
        else
          Map.put(cmds, cid, Map.put(c, "delivered", p))
        end

      _ ->
        cmds
    end
  end

  defp put_delivered(cmds, _, _), do: cmds

  # a command still marked as waiting or never marked is delivered once its user row exists; a final mark stays
  defp put_injected(cmds, cid, p) do
    case cmds[cid] do
      %{"delivered" => %{"how" => how}} when how not in @waiting_hows -> cmds
      %{} -> put_delivered(cmds, cid, %{"how" => "injected", "cmd_id" => cid, "at" => p["ts"] || Write.now_iso()})
      _ -> cmds
    end
  end

  def maybe_checkpoint(%{since_ckpt: n} = st) when n < @checkpoint_every, do: st
  def maybe_checkpoint(st), do: checkpoint(st)

  def checkpoint(st) do
    term = %{
      v: 2,
      aux: st.proj.aux,
      errors: st.proj.errors,
      tables: Polianka.Projection.Store.dump(st.proj.tables),
      ingest: st.ingest,
      host: st.host,
      native: st.native,
      commands: st.commands,
      deleted: st.deleted
    }

    case safe(fn -> st.store.checkpoint_put(st.store_name, ckpt_key(st.topic), st.seq, term) end) do
      {:error, _} ->
        # the write failed: do not claim a checkpoint, try again after a short run of events
        %{st | since_ckpt: max(@checkpoint_every - @checkpoint_retry, 0)}

      _ ->
        %{st | since_ckpt: 0}
    end
  end

  def follow(st) do
    if st.store_name == Polianka.EventStore and Process.whereis(Polianka.PubSub) do
      if Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) != :ok,
        do: Process.send_after(self(), :resubscribe, 1_000)
    end

    :ok
  end
end
