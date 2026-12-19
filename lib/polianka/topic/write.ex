defmodule Polianka.Topic.Write do
  @moduledoc """
  The append path of a topic server: building event rows, committing them to the store, folding them into the
  projection and catching up with events other writers committed. Moved out of Polianka.Topic.Server; every
  function takes the server's state map and returns it updated.
  """

  require Logger

  alias Polianka.Topic.{Append, Effects, Restore, Tables, TableSync}

  def now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp class_of(type) do
    case Map.get(Polianka.Protocol.Generated.events(), type) do
      %{class: c} -> to_string(c)
      _ -> "fact"
    end
  rescue
    _ -> "fact"
  end

  def build(st, attrs, origin) do
    a = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    type = a["type"]

    %{
      "id" => a["id"] || "e_" <> Base.encode16(:crypto.strong_rand_bytes(10), case: :lower),
      "topic" => st.topic,
      "node" => a["node"],
      "gen" => a["gen"],
      "ts" => a["ts"] || now_iso(),
      "received_at" => now_iso(),
      "type" => type,
      "class" => a["class"] || class_of(type),
      "takeaway" => a["takeaway"],
      "origin" => origin,
      "v" => a["v"] || 2,
      "payload" => a["payload"] || %{}
    }
    |> then(fn e -> if a["ext_seq"], do: Map.put(e, "ext_seq", a["ext_seq"]), else: e end)
  end

  # Lili's start-card answers launch, cancel or retry the session proposal (G31/C41). Only the topic's own server
  # decides: the hub's copy of a node-owned topic would resolve a host from the hub's edge list, fail with 'offline
  # since never' and win the shared event ids against the node's launch.
  defp followups(st, fresh) do
    if node_owned?(st.topic) do
      st
    else
      case Polianka.Tools.Hub.start_card_followups(st.proj, st.topic, fresh) do
        [] -> st
        evs -> append_followups(st, evs)
      end
    end
  end

  defp append_followups(st, evs) do
    case do_append(st, evs) do
      {:ok, _, st} -> st
      {:error, _, st} -> st
    end
  end

  defp node_owned?(topic), do: match?({:ok, _}, Polianka.TopicLink.Owner.moved_topic(topic))

  def do_append(st, events, rows \\ [])
  def do_append(st, [], _rows), do: {:ok, [], st}

  def do_append(st, events, rows), do: after_commit(st, events, Restore.safe(Append.commit(st, events, rows)))

  # what the store answered for `events`: fold them (or read the range when a foreign event came first)
  defp after_commit(st, events, result) do
    case result do
      {:ok, seqs} when is_list(seqs) ->
        # a foreign event landed before ours: folding ours alone would skip it for good, so read the range
        # (a deduped status has no seq: the first stored one decides)
        case Enum.find(seqs, &is_integer/1) do
          first when is_integer(first) and first > st.seq + 1 -> {:ok, seqs, catch_up(st)}
          _ -> {:ok, seqs, fold_appended(st, events, seqs)}
        end

      other ->
        {:error, other, st}
    end
  end

  defp fold_appended(st, events, seqs) do
    fresh = Append.fresh(st, events, seqs)
    st = Enum.reduce(fresh, st, &Restore.fold/2) |> tap(fn _ -> Polianka.Latency.mark(:fold, fresh) end)
    st = Restore.maybe_checkpoint(%{st | since_ckpt: st.since_ckpt + length(fresh)})
    Effects.broadcast(st, fresh) |> tap(fn _ -> Polianka.Latency.mark(:pubsub, fresh) end)
    Effects.wake_delegated(st, fresh)
    Effects.dev_touch(st, fresh)
    followups(st, fresh)
  end

  def catch_up(st) do
    case read_after(st, 250) do
      {:ok, l} ->
        catch_up_page(st, l)

      e ->
        Logger.warning("topic #{st.topic}: catch-up read failed #{inspect(e, limit: 5)}")
        st
    end
  end

  defp read_after(st, limit) do
    case Restore.safe(fn -> st.store.read(st.store_name, st.topic, st.seq, limit) end) do
      {:ok, l} when is_list(l) -> {:ok, l}
      l when is_list(l) -> {:ok, l}
      e -> {:error, e}
    end
  end

  @doc """
  The `:catch_up_tick`: the store head past the folded seq means a foreign append missed this server's pubsub copy.
  Folds the gap through `catch_up/1` and records `topic.caught_up` (`lag_ms`: age of the first missed event). Does
  nothing while this server has appends in flight (they fold themselves) or when the head is not ahead.
  """
  def catch_up_tick(%{appends: appends} = st) when map_size(appends) > 0, do: st

  def catch_up_tick(st) do
    case Restore.safe(fn -> st.store.last_seq(st.store_name, st.topic) end) do
      head when is_integer(head) and head > st.seq ->
        lag = first_missed_lag_ms(st)
        from = st.seq
        st = catch_up(st)
        if st.seq > from, do: record_caught_up(st, from, lag), else: st

      _ ->
        st
    end
  end

  @doc "Arm the next `:catch_up_tick`, `topic_catch_up_s` seconds from now."
  def arm_catch_up(st) do
    Process.send_after(self(), :catch_up_tick, Polianka.Config.get(:topic_catch_up_s) * 1000)
    st
  end

  defp first_missed_lag_ms(st) do
    with {:ok, [%{"received_at" => at} | _]} <- read_after(st, 1),
         {:ok, dt, _} <- DateTime.from_iso8601(at) do
      DateTime.diff(DateTime.utc_now(), dt, :millisecond)
    else
      _ -> nil
    end
  end

  defp record_caught_up(st, from, lag) do
    ev = build(st, %{type: "topic.caught_up", payload: %{from_seq: from, to_seq: st.seq, lag_ms: lag}}, "hub")

    case do_append(st, [ev]) do
      {:ok, _, st} -> st
      {:error, _, st} -> st
    end
  end

  defp catch_up_page(st, evs) do
    case Enum.filter(evs, &((&1["seq"] || 0) > st.seq)) do
      [] ->
        st

      fresh ->
        st = Enum.reduce(fresh, st, &Restore.fold/2) |> tap(fn _ -> Polianka.Latency.mark(:fold, fresh) end)
        st = Restore.maybe_checkpoint(%{st | since_ckpt: st.since_ckpt + length(fresh)})
        Effects.broadcast(st, fresh) |> tap(fn _ -> Polianka.Latency.mark(:pubsub, fresh) end)
        Effects.wake_delegated(st, fresh)
        Effects.dev_touch(st, fresh)
        st |> followups(fresh) |> catch_up()
    end
  end

  @doc """
  `{:append, events}` call: hub-origin events appended in one batch. The store call runs in a task, so a slow store
  holds only this caller: the server goes on taking calls, and answers the caller (`{:append_done, ref, result}`)
  after it folded the events. The store orders the batches; one that completes before an earlier one reads the range
  (`after_commit/3`) and the earlier one finds its events folded.
  """
  def append(st, events, from) do
    case Enum.map(events, &build(st, &1, "hub")) do
      [] ->
        {:reply, {:ok, []}, st}

      evs ->
        server = self()
        ref = make_ref()
        src = %{store: st.store, store_name: st.store_name, topic: st.topic}
        job = fn -> send(server, {:append_done, ref, Restore.safe(Append.commit(src, evs, []))}) end

        case Polianka.Topic.Offload.start(job) do
          {:ok, pid} ->
            entry = %{from: from, evs: evs, mon: Process.monitor(pid)}
            {:noreply, %{st | appends: Map.put(st.appends, ref, entry)}}

          {:error, e} ->
            Logger.error("topic #{st.topic}: append task did not start #{inspect(e, limit: 5)}")
            {:reply, {:error, {:error, e}}, st}
        end
    end
  end

  @doc "The append task answered: fold, then reply to the caller that waits."
  def append_done(st, ref, result) do
    case Map.pop(st.appends, ref) do
      {nil, _} ->
        {:noreply, st}

      {%{from: from, evs: evs, mon: mon}, rest} ->
        Process.demonitor(mon, [:flush])

        case after_commit(%{st | appends: rest}, evs, result) do
          {:ok, seqs, st} -> GenServer.reply(from, {:ok, seqs}) && {:noreply, st}
          {:error, e, st} -> GenServer.reply(from, {:error, e}) && {:noreply, st}
        end
    end
  end

  @doc "Is `mon` the monitor of an append task that has not answered?"
  def append_task?(st, mon), do: Enum.any?(st.appends, fn {_, e} -> e.mon == mon end)

  @doc "An append task died before it answered: its caller gets an error now, not a timeout."
  def append_down(st, mon, exit_reason) do
    {ref, %{from: from}} = Enum.find(st.appends, fn {_, e} -> e.mon == mon end)
    Logger.error("topic #{st.topic}: append task died #{inspect(exit_reason, limit: 5)}")
    GenServer.reply(from, {:error, {:append_task_down, exit_reason}})
    {:noreply, %{st | appends: Map.delete(st.appends, ref)}}
  end

  @doc """
  `{:import, events}` call (`Polianka.Topic.Merge`): copied history appended in one batch. Folded as a restore replay
  folds (`finalize?: false`, one rollup pass for the batch, pages reload once) and without the effects of a live
  append: copied cards must not wake a manager, copied start-card answers must not launch sessions again.
  Events another writer committed in between are folded with the batch and get their live effects.
  """
  def import(st, events) do
    evs = Enum.map(events, &build(st, &1, "hub"))

    case Restore.safe(Append.commit(st, evs, [])) do
      {:ok, seqs} when is_list(seqs) ->
        {:reply, {:ok, seqs}, import_fold(st, evs, seqs)}

      other ->
        {:reply, {:error, other}, st}
    end
  end

  defp import_fold(st, evs, seqs) do
    ints = Enum.filter(seqs, &is_integer/1)

    # a foreign event landed before ours: read the whole range (as `do_append` does), else ours are the range
    fresh =
      case ints do
        [first | _] when first > st.seq + 1 -> read_through(st, st.seq, Enum.max(ints), [])
        _ -> Append.fresh(st, evs, seqs)
      end

    ids = MapSet.new(evs, & &1["id"])
    from = st.seq
    st = Enum.reduce(fresh, st, &Restore.fold(&1, &2, false))

    st =
      if st.seq > from,
        do: %{st | proj: TableSync.finish_replay(st.proj, st.topic, st.seq)},
        else: st

    st = Restore.maybe_checkpoint(%{st | since_ckpt: st.since_ckpt + length(fresh)})
    Tables.ready(st.topic, st.seq)
    TableSync.announce_all(st.topic, st.seq)
    Effects.broadcast_folds(st, fresh)

    case Enum.reject(fresh, &MapSet.member?(ids, &1["id"])) do
      [] ->
        st

      foreign ->
        Effects.broadcast(st, foreign)
        Effects.wake_delegated(st, foreign)
        Effects.dev_touch(st, foreign)
        followups(st, foreign)
    end
  end

  defp read_through(st, after_seq, last, acc) do
    case Restore.safe(fn -> st.store.read(st.store_name, st.topic, after_seq, 250) end) do
      {:ok, l} when is_list(l) ->
        read_page(st, l, last, acc)

      l when is_list(l) ->
        read_page(st, l, last, acc)

      # the seq stays where the read stopped: the next append's catch-up reads the rest
      e ->
        Logger.warning("topic #{st.topic}: import read failed #{inspect(e, limit: 5)}")
        acc
    end
  end

  defp read_page(_st, [], _last, acc), do: acc

  defp read_page(st, l, last, acc) do
    acc = acc ++ Enum.filter(l, &((&1["seq"] || 0) <= last))
    top = List.last(l)["seq"] || last
    if top >= last, do: acc, else: read_through(st, top, last, acc)
  end

  @doc "R43: the debounced dev/ commit landed; record dev.committed (TS root.ts devRepo.onCommit)."
  def dev_committed(st, r) do
    p = Map.take(r, ["sha", "files", "bytes", "excluded", "reason", "message"])
    node = List.first(r["nodes"] || [])

    case do_append(st, [build(st, %{type: "dev.committed", node: node, payload: p}, "hub")]) do
      {:ok, _, st} ->
        {:noreply, st}

      {:error, e, st} ->
        Logger.warning("topic #{st.topic}: dev.committed not recorded: #{inspect(e)}")
        {:noreply, st}
    end
  end
end
