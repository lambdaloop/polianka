defmodule Polianka.Topic.Server do
  @moduledoc """
  The single writer of one topic (§3.2): appends events to the store, folds them into the projection,
  keeps the ingest ack state and the command queue (see Polianka.Topic for the public API).
  """
  use GenServer, restart: :transient
  require Logger

  alias Polianka.Commands.{Dispatch, Native, Parity, Queue, Shadow}
  alias Polianka.Projection.Changes
  alias Polianka.Topic
  alias Polianka.Topic.{Ingest, Tables, TableSync, Transcript}

  @vsn 4
  @checkpoint_every 200

  def child_spec(opts) do
    %{id: Polianka.Topic.Server, start: {__MODULE__, :start_link, [opts]}, restart: :transient}
  end

  def start_link(opts) do
    topic = Keyword.fetch!(opts, :topic)
    GenServer.start_link(__MODULE__, opts, name: Topic.via(topic), hibernate_after: Polianka.Config.get(:hibernate_after_ms))
  end

  # ---------------------------------------------------------------- init / replay

  @impl true
  def init(opts) do
    topic = Keyword.fetch!(opts, :topic)

    case Topic.note_start(topic) do
      :errored ->
        Logger.error("topic #{topic}: restart budget exhausted, marked errored")
        :ignore

      :ok ->
        st = %{
          topic: topic,
          store: Topic.store(),
          store_name: Topic.store_name(),
          proj_mod: Topic.projection(),
          proj: nil,
          seq: 0,
          since_ckpt: 0,
          ingest: Ingest.new(),
          host: nil,
          # edge name when the topic runs on an Elixir edge (topic.hello payload "native" => true)
          native: nil,
          commands: %{},
          waiters: %{},
          snap_sha: %{},
          deleted: false,
          vsn: @vsn
        }

        # A store read error (timeout, store still :starting, down) is an init failure, never an
        # empty stream: coming up with a partial projection would later be checkpointed at a
        # higher seq and lose ext_seq dedup (review S4). The restart budget applies.
        # follow appends by other writers (tool handler, edge link core) so live pages update;
        # subscribe before the replay so nothing committed in between is missed
        follow(st)

        try do
          {:ok, st |> Map.put(:tools, Polianka.Topic.Tools.new()) |> restore() |> tap(fn _ -> send(self(), :resume_open) end)}
        catch
          {:store_unavailable, _} = e ->
            Logger.error("topic #{topic}: replay failed #{inspect(e)}")
            {:stop, e}
        end
    end
  end

  @impl true
  def code_change(_old, st, _extra) when is_map(st) do
    st = if is_binary(st[:topic]), do: store_backed(st), else: st
    {:ok, st |> Map.drop([:conn, :ts_host, :hello, :ext_offline]) |> Map.put_new(:tools, Polianka.Topic.Tools.new()) |> Map.put(:vsn, @vsn)}
  end

  # vsn 3 -> 4: the projection's tables moved from the process heap (maps in `st.proj`) into the topic's ETS table
  # (`Tables`), and the per-topic rows cache (a pdict ETS registered under {:topic_ets, topic}) is gone.
  defp store_backed(%{topic: topic, proj: %{tables: tabs} = proj} = st) when is_map(tabs) and not is_struct(tabs) do
    drop_rows_cache(topic)
    tid = Tables.reset(topic)
    watch_tables()
    proj = import_map(topic, tid, proj)
    Tables.ready(topic, st[:seq] || 0)
    %{st | proj: proj}
  end

  defp store_backed(%{topic: topic} = st) do
    drop_rows_cache(topic)
    watch_tables()
    st
  end

  # The rows live in the owner's ETS table: when the owner goes (restart, a node that swaps its tree) this server
  # holds a handle on a deleted table, so it stops and is started again from checkpoint + store.
  defp watch_tables, do: Process.put(:tables_ref, Tables.watch())

  defp drop_rows_cache(topic) do
    case Process.delete(:rows_cache) do
      nil -> :ok
      tab -> try(do: :ets.delete(tab), rescue: (ArgumentError -> :ok))
    end

    Registry.unregister(Polianka.Registry, {:topic_ets, topic})
  end

  # a map projection (checkpoint of vsn <= 3, hot-loaded state): finalize it, move its rows into the table
  defp import_map(topic, tid, proj_map) do
    fin = Polianka.Projection.finalize(proj_map)
    Tables.load(topic, Changes.snapshot(fin))
    %{Polianka.Projection.new_store(tid) | aux: fin.aux, errors: fin.errors}
  end

  # Complexity grew by the retire-TS edit, split planned in step 16.
  # credo:disable-for-next-line
  defp restore(st) do
    tid = Tables.reset(st.topic)
    watch_tables()
    {seq, term, proj} = load_checkpoint(st, tid)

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

    stored = safe(fn -> st.store.entities(st.store_name, "hub_command", st.topic) end)

    st =
      case stored do
        # a stored row older than the delivery mark persistence has no "delivered": keep the checkpoint's
        rows when is_list(rows) -> %{st | commands: Map.merge(st.commands, Map.new(rows), fn _id, old, new -> keep_delivered(old, new) end)}
        e -> throw({:store_unavailable, e})
      end

    st = %{st | proj: st.proj |> Polianka.Projection.MessageStatus.backfill(st.commands) |> TableSync.flush(st.topic)}
    st = replay(st, seq)
    # the tables now are the projection at st.seq: readers may use them, pages reload
    Tables.ready(st.topic, st.seq)
    TableSync.announce_all(st.topic, st.seq)
    # a topic server coming up (e.g. an imported topic started on demand) adds/refreshes a home row
    topics_changed()

    # ext_seq is not a store column: the ack state has its own small checkpoint row, written per ext batch
    case safe(fn -> st.store.checkpoint_get(st.store_name, ingest_key(st.topic)) end) do
      {_, %Ingest{} = ing} -> %{st | ingest: ing}
      {_, ing} when is_map(ing) -> %{st | ingest: Map.merge(st.ingest, ing)}
      nil -> st
      e -> throw({:store_unavailable, e})
    end
  end

  defp ingest_key(topic), do: "ingest:" <> topic

  # The projection checkpoint is `%{v: 2, aux, errors, tables: [{table, key, row}], ingest, host, ...}` under
  # `ckpt_key/1` (the rows go back into the topic's table). The key of vsn <= 3 (`%{proj: map, ...}` under the bare
  # topic) is still read when it is newer or the only one: an upgraded node imports it, a downgraded one wrote it.
  # The old key is never overwritten by this code, so a downgrade replays from where that checkpoint left off.
  defp load_checkpoint(st, tid) do
    v2 = read_checkpoint(st, ckpt_key(st.topic))
    v1 = read_checkpoint(st, st.topic)

    case {v2, v1} do
      {{s2, %{v: 2} = t}, {s1, _}} when s2 >= s1 -> from_v2(st, tid, s2, t)
      {{s2, %{v: 2} = t}, nil} -> from_v2(st, tid, s2, t)
      {_, {s1, t}} -> {s1, t, if(is_map(t[:proj]), do: import_map(st.topic, tid, t.proj), else: Polianka.Projection.new_store(tid))}
      {_, nil} -> {0, %{}, Polianka.Projection.new_store(tid)}
    end
  end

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
        st = Enum.reduce(evs, st, &fold/2)
        replay(st, st.seq)
    end
  end

  defp fold(ev, st) do
    Polianka.Core.Indexes.note(st.topic, [ev])
    st = %{st | proj: TableSync.fold(st, ev), seq: max(st.seq, ev["seq"] || st.seq)}

    case ev do
      %{"origin" => "ext", "ext_seq" => n} when is_integer(n) -> %{st | ingest: Ingest.note(st.ingest, n)}
      # a hello routes commands to the edge when it is native, otherwise the topic has no edge
      %{"type" => "topic.hello", "payload" => %{"host" => h} = p} ->
        if p["native"] == true,
          do: %{st | host: h, native: p["edge"] || h},
          else: %{st | host: h, native: nil}
      # tombstone (hub archive.py): the topic was deleted permanently; roots are refused with 4006
      %{"type" => "topic.deleted"} -> %{st | deleted: true}
      _ -> st
    end
  end

  # Store failures (timeouts under a busy writer, store restarting) are logged, not
  # swallowed: callers keep going with {:error, _} as before.
  defp safe(f) do
    f.()
  rescue
    e ->
      Logger.error("topic store call raised: #{Exception.message(e)}")
      {:error, e}
  catch
    :exit, r ->
      Logger.warning("topic store call exited: #{inspect(r, limit: 5, printable_limit: 120)}")
      {:error, r}
  end

  # ---------------------------------------------------------------- append core

  defp now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp class_of(type) do
    case Map.get(Polianka.Protocol.Generated.events(), type) do
      %{class: c} -> to_string(c)
      _ -> "fact"
    end
  rescue
    _ -> "fact"
  end

  defp build(st, attrs, origin) do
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

  # Lili's start-card answers launch, cancel or retry the session proposal (G31/C41); with the global
  # tool handler it does this itself, so only when tools run in the topic
  defp followups(st, fresh) do
    if Polianka.Flags.on?(st.topic, :tools_per_topic) do
      case Polianka.Core.ToolHandler.Tools.start_card_followups(st.proj, st.topic, fresh) do
        [] ->
          st

        evs ->
          case do_append(st, evs) do
            {:ok, _, st} -> st
            {:error, _, st} -> st
          end
      end
    else
      st
    end
  end

  # ---- agent tool calls (flag :tools_per_topic), see Polianka.Topic.Tools
  defp tool_hooks do
    %{
      proj: & &1.proj,
      store: & &1.store_name,
      topic: & &1.topic,
      per_topic: true,
      append: fn st, topic, events, rows ->
        if topic != st.topic do
          {:error, "tool for #{topic} ran in topic #{st.topic}"}
        else
          case do_append(st, events, rows) do
            {:ok, _, st} -> {:ok, st}
            {:error, e, _} -> {:error, "event store: #{inspect(e)}"}
          end
        end
      end
    }
  end

  defp tools_result({:reply, reply, ts, st}), do: {:reply, reply, %{st | tools: ts}}
  defp tools_result({:noreply, ts, st}), do: {:noreply, %{st | tools: ts}}

  defp do_append(st, events, rows \\ [])
  defp do_append(st, [], _rows), do: {:ok, [], st}

  defp do_append(st, events, rows) do
    commit =
      if rows == [],
        do: fn -> st.store.append(st.store_name, st.topic, events, 10_000) end,
        else: fn -> st.store.append_with_entities(st.store_name, st.topic, events, rows, 10_000) end

    case safe(commit) do
      {:ok, seqs} when is_list(seqs) ->
        stored = Enum.zip_with(events, seqs, fn e, s -> e |> Map.put("seq", s) |> Map.put_new("topic", st.topic) |> Map.put_new("received_at", e["ts"]) end) |> tap(fn _ -> Polianka.Latency.mark(:commit, events) end)
        # idempotent re-append returns already-assigned seqs; only fold new ones
        fresh = Enum.filter(stored, &(&1["seq"] > st.seq))
        st = Enum.reduce(fresh, st, &fold/2) |> tap(fn _ -> Polianka.Latency.mark(:fold, fresh) end)
        st = mark_delivered(st, fresh)
        st = maybe_checkpoint(%{st | since_ckpt: st.since_ckpt + length(fresh)})
        broadcast(st, fresh) |> tap(fn _ -> Polianka.Latency.mark(:pubsub, fresh) end)
        wake_delegated(st, fresh)
        dev_touch(st, fresh)
        {:ok, seqs, followups(st, fresh)}

      other ->
        {:error, other, st}
    end
  end

  # hub reduce input.delivered / control.applied: the command's delivery is recorded on it
  defp mark_delivered(st, evs) do
    Enum.reduce(evs, st, fn
      %{"type" => "input.delivered", "payload" => p}, st -> put_delivered(st, p["cmd_id"] || p["cmd"], p)
      %{"type" => "control.applied", "payload" => p}, st -> put_delivered(st, p["cmd"], Map.put(p, "applied", true))
      # jcode took the queued steer into its turn: the durable user row carries the command id
      %{"type" => "user", "payload" => %{"cmd_id" => cid} = p}, st when is_binary(cid) -> put_injected(st, cid, p)
      _, st -> st
    end)
  end

  # delivery is a durable fact about the command: it survives a topic restart (the web page reads it to
  # show queued / delivered, and a lost mark left "queued" on the bubble for good)
  @waiting_hows ~w(queued restarting starting held)
  defp put_delivered(st, cid, p) when is_binary(cid) do
    case st.commands[cid] do
      %{} = c ->
        # the user row can land before the edge's "queued" mark: injected is the later fact
        if get_in(c, ["delivered", "how"]) == "injected" and p["how"] in @waiting_hows and not is_map_key(p, "applied") do
          st
        else
          c = Map.put(c, "delivered", p)
          persist_cmd(st, c)
          put_cmd(st, c)
        end

      _ -> st
    end
  end

  defp put_delivered(st, _, _), do: st

  # a command still marked as waiting (queued behind a tool call, target restarting/starting) or never marked
  # is delivered once its user row exists; a final mark (steer, failed ...) stays
  defp put_injected(st, cid, p) do
    case st.commands[cid] do
      %{"delivered" => %{"how" => how}} when how not in @waiting_hows -> st
      %{} -> put_delivered(st, cid, %{"how" => "injected", "cmd_id" => cid, "at" => p["ts"] || now_iso()})
      _ -> st
    end
  end

  defp keep_delivered(%{"delivered" => d}, %{} = new) when is_map(d) and not is_map_key(new, "delivered"), do: Map.put(new, "delivered", d)
  defp keep_delivered(_old, new), do: new

  defp broadcast(_st, []), do: :ok

  defp broadcast(st, evs) do
    if Process.whereis(Polianka.PubSub) do
      Phoenix.PubSub.broadcast(Polianka.PubSub, "topic:" <> st.topic, {:events, evs})
    end

    # cached page reads of this topic are out of date now (PoliankaWeb.PageCache)
    # with the batch's event types, so it can keep entries a batch of transcript-only events leaves as they were
    if Process.whereis(Polianka.PubSub) do
      kinds = evs |> Enum.map(&(is_map(&1) && &1["type"])) |> Enum.uniq()
      Phoenix.PubSub.broadcast(Polianka.PubSub, "topic_folds", {:folded, st.topic, kinds})
    end

    # every fold can move the topic's home row (last_event_at, attention, rollup); subscribers debounce
    topics_changed()

    :ok
  rescue
    _ -> :ok
  end

  @doc false
  # which fresh event (if any) triggers a dev/ auto-commit: `{reason, node}` or nil
  def dev_trigger(fresh) do
    cond do
      e = Enum.find(fresh, &(&1["type"] == "turn.ended")) -> {"auto", e["node"]}
      Enum.any?(fresh, &(&1["type"] == "ledger.appended")) -> {"ledger", nil}
      true -> nil
    end
  end

  # at most one "topics" broadcast per second per topic (leading edge, plus one trailing broadcast)
  @topics_changed_ms 1000
  defp topics_changed do
    now = System.monotonic_time(:millisecond)
    last = Process.get(:topics_changed_at, now - @topics_changed_ms)

    cond do
      now - last >= @topics_changed_ms -> broadcast_topics_changed(now)
      Process.get(:topics_changed_pending) -> :ok
      true ->
        Process.put(:topics_changed_pending, true)
        Process.send_after(self(), :topics_changed, @topics_changed_ms - (now - last))
    end

    :ok
  end

  defp broadcast_topics_changed(now) do
    Process.put(:topics_changed_at, now)
    Process.delete(:topics_changed_pending)
    if Process.whereis(Polianka.PubSub), do: Phoenix.PubSub.broadcast(Polianka.PubSub, "topics", {:topics_changed})
    :ok
  rescue
    _ -> :ok
  end

  defp maybe_checkpoint(%{since_ckpt: n} = st) when n < @checkpoint_every, do: st
  defp maybe_checkpoint(st), do: checkpoint(st)

  defp checkpoint(st) do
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

    safe(fn -> st.store.checkpoint_put(st.store_name, ckpt_key(st.topic), st.seq, term) end)
    %{st | since_ckpt: 0}
  end

  # ---------------------------------------------------------------- calls

  @impl true
  def handle_call({:tool, frame, sent_ms}, from, st),
    do: Polianka.Topic.Tools.call({frame, st.topic, sent_ms}, from, st.tools, st, tool_hooks()) |> tools_result()

  def handle_call({:append, events}, _from, st) do
    evs = Enum.map(events, &build(st, &1, "hub"))

    case do_append(st, evs) do
      {:ok, seqs, st} -> {:reply, {:ok, seqs}, st}
      {:error, e, st} -> {:reply, {:error, e}, st}
    end
  end

  def handle_call(:projection, _from, st), do: {:reply, {:ok, st.proj}, st}
  def handle_call(:idle_stop, _from, st), do: Polianka.Topic.Idle.server_stop(st)

  def handle_call(:info, _from, st) do
    {:reply,
     {:ok,
      %{
        topic: st.topic,
        seq: st.seq,
        host: st.host,
        # live presence: the native edge's link is up
        online: native_up?(Map.get(st, :native)),
        ack: Ingest.contiguous_high(st.ingest),
        commands: map_size(st.commands)
      }}, st}
  end

  def handle_call({:get_command, id}, _from, st), do: {:reply, Map.fetch(st.commands, id) |> ok_or(:not_found), st}

  def handle_call({:await_command, id, timeout}, from, st) do
    case Map.fetch(st.commands, id) do
      :error ->
        {:reply, {:error, :not_found}, st}

      {:ok, %{"status" => s} = c} when s in ["ok", "failed"] ->
        {:reply, {:ok, c}, st}

      {:ok, _} ->
        ref = make_ref()
        Process.send_after(self(), {:await_timeout, id, ref}, timeout)
        {:noreply, %{st | waiters: Map.update(st.waiters, id, [{from, ref}], &[{from, ref} | &1])}}
    end
  end

  # Complexity grew by the retire-TS edit, split planned in step 16.
  # credo:disable-for-next-line
  def handle_call({:command, attrs}, _from, st) do
    a = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    op = a["op"]
    args = a["args"] || %{}
    {q, durable} = command_flags(op, args)

    dup =
      (a["id"] && st.commands[a["id"]]) ||
        (a["idem_key"] &&
           Enum.find_value(st.commands, fn {_, c} -> if c["idem_key"] == a["idem_key"], do: c end))

    cond do
      dup ->
        {:reply, {:ok, dup}, st}

      st.native == nil and not q ->
        {:reply, {:error, :offline_node}, st}

      true ->
        cmd = %{
          "id" => a["id"] || "c_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
          "op" => op,
          "args" => args,
          "node" => a["node"],
          "actor" => a["actor"],
          "via" => a["via"],
          "idem_key" => a["idem_key"],
          "created_at" => now_iso(),
          "queueable" => q,
          "durable" => durable,
          "expires_at" => if(!durable, do: DateTime.utc_now() |> DateTime.add(24 * 3600) |> DateTime.to_iso8601()),
          "status" => "queued",
          "gen" => nil
        }

        cmd =
          if st.native do
            mark_sent(cmd, nil)
          else
            cmd
          end

        with {:ok, st, cmd} <- native_answer(st, cmd),
             :ok <- persist_cmd(st, cmd) do
            {audit, st} = Map.pop(st, :audit_next)

            cond do
              audit != nil -> :ok
              st.native -> send_native(st, cmd)
              true -> :ok
            end

            st = st |> put_cmd(cmd) |> shadow_created(cmd)
            st = if audit, do: start_audit(st, cmd, audit), else: st
            {:reply, {:ok, cmd}, st}
        else
          # handled entirely by the hub (no edge round trip): recorded as done
          {:done, st, cmd, data} ->
            case persist_cmd(st, cmd) do
              :ok ->
                st = finish(shadow_created(put_cmd(st, cmd), cmd), cmd, "ok", nil, nil, data)
                {:reply, {:ok, st.commands[cmd["id"]]}, st}
              {:error, e} -> {:reply, {:error, {:store_unavailable, e}}, st}
            end
          {:refused, why, st} -> {:reply, {:error, why}, st}
          {:error, e} -> {:reply, {:error, {:store_unavailable, e}}, st}
        end
    end
  end

  # ---- ext queries (hub query.py, core §7.7): the subset a root needs to run a topic

  # hub row 82 (TS last_seen node:<id>): remember how far a reader has seen a session; replies with
  # the previous mark (nil on a first visit) and the new one
  def handle_call({:mark_seen, node}, _from, st) when is_binary(node) do
    k = "seen:node:" <> node
    prev = case safe(fn -> st.store.meta_get(st.store_name, k) end) do
      {:ok, v} when is_integer(v) -> v
      {:ok, v} when is_binary(v) -> (case Integer.parse(v) do {n, ""} -> n; _ -> nil end)
      _ -> nil
    end

    safe(fn -> st.store.meta_put(st.store_name, k, Integer.to_string(st.seq)) end)
    {:reply, {:ok, %{"prev" => prev, "seen" => st.seq}}, st}
  end

  # search asks another server: answer off-process so a slow index never stalls the topic
  def handle_call({:query, "search", args}, from, st) when is_map(args) do
    topic = st.topic
    Task.start(fn -> GenServer.reply(from, search_query(args, topic)) end)
    {:noreply, st}
  end

  def handle_call({:query, op, args}, _from, st) do
    {:reply, query(op, args, st), st}
  end

  @impl true
  def handle_cast({:cmd_result, pid, f}, st) do
    case {is_nil(pid) and not is_nil(st.native), Map.fetch(st.commands, f["id"])} do
      {true, {:ok, %{"status" => "sent"} = c}} ->
        {status, err} = if f["ok"], do: {"ok", nil}, else: {"failed", f["error"] || "refused"}

        case put_pull_result(st, c, f) do
          :ok -> {:noreply, finish(st, c, status, err, f["detail"], f["data"])}
          e ->
            Logger.error("topic #{st.topic}: transcript pull not stored: #{inspect(e)}")
            {:noreply, finish(st, c, "failed", "store_unavailable", nil, nil)}
        end

      _ ->
        {:noreply, st}
    end
  end

  defp put_pull_result(st, %{"op" => "transcript_pull", "node" => node, "args" => args},
         %{"ok" => true, "data" => %{"entries" => entries}}) when is_list(entries) do
    since = if args["entry"], do: nil, else: args["since"] || :start
    put_transcript(st, node, entries, since)
  end

  defp put_pull_result(_, _, _), do: :ok

  defp put_transcript(st, node, entries, since) do
    safe(fn -> Transcript.put(st.store, st.store_name, st.topic, node, entries, since) end)
  end

  @impl true
  # An audit answer task (audit R5): git runs off the topic process; the command goes to the edge
  # once the revert is done, with its outcome as the delivered text.
  def handle_info({ref, r}, st) when is_reference(ref) do
    case Map.pop(Map.get(st, :audit_tasks, %{}), ref) do
      {nil, _} -> {:noreply, st}
      {cmd, rest} ->
        Process.demonitor(ref, [:flush])
        {:noreply, audit_done(Map.put(st, :audit_tasks, rest), cmd, r)}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, why}, st) do
    cond do
      ref == Process.get(:tables_ref) -> {:stop, :tables_restarted, st}
      is_map_key(st, :audit_tasks) and is_map_key(st.audit_tasks, ref) -> {:noreply, audit_down(st, ref, why)}
      true -> {:noreply, st}
    end
  end

  def handle_info({:await_timeout, id, ref}, st), do: {:noreply, await_timeout(st, id, ref)}

  def handle_info(:topics_changed, st), do: (broadcast_topics_changed(System.monotonic_time(:millisecond)); {:noreply, st})

  # another writer committed to this topic: read what we have not folded, in store order
  def handle_info({:appended, topic, evs}, %{topic: topic} = st) do
    if Enum.any?(evs, &((&1["seq"] || 0) > st.seq)), do: {:noreply, catch_up(st)}, else: {:noreply, st}
  end

  def handle_info({:appended, _, _}, st), do: {:noreply, st}

  def handle_info({:io_done, ref, key, result}, st),
    do: Polianka.Topic.Tools.io_done(ref, key, result, st.tools, st, tool_hooks()) |> tools_result()

  def handle_info({:io_timeout, ref, key}, st),
    do: Polianka.Topic.Tools.io_timeout(ref, key, st.tools, st, tool_hooks()) |> tools_result()

  def handle_info(:resubscribe, st) do
    follow(st)
    {:noreply, catch_up(st)}
  end

  def handle_info({:persist_finished, done}, st), do: {:noreply, finish_persist(st, done)}

  # R43: the debounced dev/ commit landed; record dev.committed (TS root.ts devRepo.onCommit)
  def handle_info({:dev_committed, r}, st) do
    p = Map.take(r, ["sha", "files", "bytes", "excluded", "reason", "message"])
    node = List.first(r["nodes"] || [])
    case do_append(st, [build(st, %{type: "dev.committed", node: node, payload: p}, "hub")]) do
      {:ok, _, st} -> {:noreply, st}
      {:error, e, st} -> Logger.warning("topic #{st.topic}: dev.committed not recorded: #{inspect(e)}"); {:noreply, st}
    end
  end

  def handle_info(:parity_tick, st), do: (Parity.tick(st); {:noreply, resume_open(st)})
  def handle_info(:resume_open, st), do: {:noreply, resume_open(st)}
  def handle_info(_, st), do: {:noreply, st}

  defp follow(st) do
    if st.store_name == Polianka.EventStore and Process.whereis(Polianka.PubSub) do
      if Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) != :ok,
        do: Process.send_after(self(), :resubscribe, 1_000)
    end

    :ok
  end

  defp catch_up(st) do
    case safe(fn -> st.store.read(st.store_name, st.topic, st.seq, 250) end) do
      {:ok, l} when is_list(l) -> catch_up_page(st, l)
      l when is_list(l) -> catch_up_page(st, l)
      e ->
        Logger.warning("topic #{st.topic}: catch-up read failed #{inspect(e, limit: 5)}")
        st
    end
  end

  defp catch_up_page(st, evs) do
    case Enum.filter(evs, &((&1["seq"] || 0) > st.seq)) do
      [] ->
        st

      fresh ->
        st = Enum.reduce(fresh, st, &fold/2) |> tap(fn _ -> Polianka.Latency.mark(:fold, fresh) end)
        st = mark_delivered(st, fresh)
        st = maybe_checkpoint(%{st | since_ckpt: st.since_ckpt + length(fresh)})
        broadcast(st, fresh) |> tap(fn _ -> Polianka.Latency.mark(:pubsub, fresh) end)
        wake_delegated(st, fresh)
        dev_touch(st, fresh)
        st |> followups(fresh) |> catch_up()
    end
  end

  @impl true
  def terminate(:tables_restarted, _st), do: :ok

  def terminate(_reason, st) do
    # the tables stop being the topic's answer (nobody folds events any more) until the next restore
    Tables.unready(st.topic)
    checkpoint(st)
  end

  # ---------------------------------------------------------------- queries

  @doc false
  defdelegate query(op, args, st), to: Polianka.Topic.Queries
  @doc false
  defdelegate search_query(args, topic), to: Polianka.Topic.Queries
  @doc false
  defdelegate search_query(args, topic, server), to: Polianka.Topic.Queries

  # ---------------------------------------------------------------- helpers

  defp audit_down(st, ref, why) do
    {cmd, rest} = Map.pop(st.audit_tasks, ref)
    Logger.error("topic #{st.topic}: audit answer task crashed: #{inspect(why, limit: 20)}")
    r = %{"outcome" => "failed", "deliver" => "(audit action failed: #{inspect(why, limit: 5)}; nothing was reverted)"}
    audit_done(%{st | audit_tasks: rest}, cmd, r)
  end

  defp await_timeout(st, id, ref) do
    {mine, rest} = Enum.split_with(Map.get(st.waiters, id, []), fn {_, r} -> r == ref end)
    Enum.each(mine, fn {from, _} -> GenServer.reply(from, Map.fetch(st.commands, id) |> ok_or(:not_found)) end)
    %{st | waiters: Map.put(st.waiters, id, rest)}
  end

  defp ok_or({:ok, v}, _), do: {:ok, v}
  defp ok_or(:error, e), do: {:error, e}

  defp command_flags(op, args) do
    meta = Map.get(Polianka.Protocol.Generated.ops(), op, %{})
    q = if op == "rpc", do: get_in(args, ["rpc", "type"]) in ["prompt", "follow_up"], else: meta[:q] == true
    {q, meta[:d] == true}
  end

  defp mark_sent(c, gen), do: Map.merge(c, %{"status" => "sent", "gen" => gen, "sent_at" => now_iso()})

  # Native topics (§7): the command goes to the Elixir edge over EdgeLink. Core.command is durable and async;
  # with the command log on (flag :command_log) the topic's Commands.Queue sends and retries it, otherwise a task
  # polls its status. Either way the answer comes back as the same :cmd_result cast.
  defp send_native(st, c) do
    edge = st.native
    sender = Polianka.Config.get(:native_command_sender) || &Native.command/3
    frame = %{"op" => c["op"], "node" => c["node"], "topic" => st.topic, "args" => c["args"], "actor" => c["actor"], "cmd_id" => c["id"]}
    # a native rewrite (request_review -> spawn) carries extra top-level edge fields in "wire"
    frame = if is_map(c["wire"]), do: Map.merge(frame, c["wire"]), else: frame
    send = fn -> sender.(edge, c["id"], frame) end
    me = self()

    with true <- Dispatch.enabled?(st.topic), :ok <- Queue.submit(st.topic, %{id: c["id"], cmd: c, frame: frame, send: send, reply_to: me}) do
      :ok
    else
      _ ->
        Polianka.Bg.start("topic #{st.topic} native command #{c["id"]}", fn ->
          out = try(do: Dispatch.attempt(st.topic, c, frame, send), catch: (k, e -> {:error, "native_crash: #{inspect({k, e})}"}))
          GenServer.cast(me, {:cmd_result, nil, Map.put(Dispatch.to_result(frame, out), "id", c["id"])})
        end)

        :ok
    end
  end

  # after a restart (and on every parity tick) the open native commands are handed to the queue again
  defp resume_open(st) do
    if st.native && Dispatch.enabled?(st.topic) do
      for {_, %{"status" => "sent"} = c} <- st.commands, do: send_native(st, c)
    end

    st
  end

  defp put_cmd(st, c), do: %{st | commands: Map.put(st.commands, c["id"], c)}

  defp persist_cmd(st, c) do
    safe(fn -> st.store.entity_put(st.store_name, "hub_command", c["id"], st.topic, c) end)
  end

  # command log (spec 06) shadow: every handled command and its final result is also an event, the
  # `commands` projection is compared with hub_command by Parity. Never fails the command.
  defp shadow_created(st, c) do
    Parity.arm()
    shadow_append(st, "command.created", c["node"], Shadow.created(c))
  end

  defp shadow_result(st, %{"status" => status} = done) when status in ["ok", "error", "failed", "expired"] do
    shadow_append(st, "command.result", done["node"], Shadow.result(done))
  end

  defp shadow_result(st, _), do: st

  defp shadow_append(st, type, node, payload) do
    case do_append(st, [build(st, %{type: type, node: node, payload: payload}, "hub")]) do
      {:ok, _, st} -> st
      {:error, e, st} -> Logger.warning("topic #{st.topic}: #{type} shadow not recorded: #{inspect(e, limit: 5)}"); st
    end
  end

  defp finish(st, c, status, err, detail, data) do
    done = Map.merge(c, %{"status" => status, "error" => err, "detail" => detail, "data" => data, "done_at" => now_iso()})
    finish_persist(st, done)
  end

  defp finish_persist(st, done) do
    case persist_cmd(st, done) do
      :ok ->
        {ws, waiters} = Map.pop(st.waiters, done["id"], [])
        Enum.each(ws, fn {from, _} -> GenServer.reply(from, {:ok, done}) end)
        %{put_cmd(st, done) | waiters: waiters} |> shadow_result(done)

      {:error, e} ->
        Logger.error("topic #{st.topic}: retrying command result persistence: #{inspect(e)}")
        Process.send_after(self(), {:persist_finished, done}, 1_000)
        put_cmd(st, %{done | "status" => "persisting"})
    end
  end

  defp native_up?(nil), do: false

  defp native_up?(edge) do
    case Polianka.EdgeLink.Core.edges((Polianka.Config.get(:edge_core) || Polianka.EdgeLink.Core)) do
      %{^edge => %{up: true}} -> true
      _ -> false
    end
  catch
    _, _ -> false
  end

  # TS asks.ts:199-221 answer validation (question sets, free text, review notes)
  defp checked(ask, args), do: Polianka.Asks.AnswerCheck.check(ask, Map.drop(args, ["ask", "access", "model", "thinking", "sha", "ask_record"]))

  defp native_record(st, ask, aid, option, args, cmd) do
    ans =
      %{"option" => option && to_string(option), "text" => args["text"], "actor" => cmd["actor"] || "human", "via" => cmd["via"] || "web", "at" => now_iso()}
      |> then(fn m -> if args["answers"], do: Map.put(m, "answers", args["answers"]), else: m end)

    ev = build(st, %{type: "ask.answered", node: ask["node"] || cmd["node"], payload: %{"ask" => aid, "answer" => ans}}, "hub")

    case do_append(st, [ev]) do
      {:ok, _, st} -> gate_answer(st, ask, ans, put_in(cmd, ["args", "ask_record"], ask_record(ask)))
      {:error, e, st} -> {:refused, {:store_unavailable, e}, st}
    end
  end

  # A TS root records ask.answered itself (asks.ts answer). On a native topic the hub owns the
  # card, so it checks the answer and records it before the edge delivers the text to the session.
  defp native_answer(%{native: nil} = st, cmd), do: {:ok, st, cmd}

  defp native_answer(st, %{"op" => "answer_ask", "args" => args} = cmd) do
    aid = args["ask"]
    ask = aid && Enum.find(st.proj_mod.rows(st.proj, "asks"), &(&1["id"] == aid))
    option = args["option"] || args["answer"]
    ids = for o <- List.wrap(ask && ask["options"]), do: (if is_map(o), do: to_string(o["id"] || o["label"]), else: to_string(o))

    cond do
      ask == nil -> {:ok, st, cmd}
      # approval.delegated closed the card for Lili; the delegated answer itself is still delivered
      ask["status"] == "answered" and is_map(ask["answer"]) and ask["answer"]["pending"] == true and
          to_string(option) == to_string(ask["answer"]["option"]) -> native_record(st, ask, aid, option, args, cmd)
      ask["status"] != "open" -> {:refused, {:already_answered, ask["status"]}, st}
      option != nil and ids != [] and to_string(option) not in ids -> {:refused, {:invalid_option, ids}, st}
      match?({:error, _}, checked(ask, args)) -> {:refused, {:invalid_answer, elem(checked(ask, args), 1)}, st}
      true -> native_record(st, ask, aid, option, Map.merge(args, elem(checked(ask, args), 1)), cmd)
    end
  end

  # G43 (TS resultsrt.ts review): Lili's accept/reject on a result. The hub records
  # result.reviewed (+ the accepted ledger fact or its revert); the edge then delivers the notice.
  defp native_answer(st, %{"op" => "review_result"} = cmd) do
    case Polianka.Broker.ResultReview.review(cmd, &st.proj_mod.rows(st.proj, &1), now_iso()) do
      {:error, why} -> {:refused, why, st}
      {:ok, evs, info} ->
        evs = Enum.map(evs, &build(st, &1, "hub"))
        case do_append(st, evs) do
          {:ok, _, st} ->
            args = Map.merge(cmd["args"] || %{}, %{"owner" => info.owner, "deliver" => info.deliver, "fact" => info.fact})
            {:ok, st, Map.put(cmd, "args", args)}
          {:error, e, st} -> {:refused, {:store_unavailable, e}, st}
        end
    end
  end

  # R45 (TS intents.ts resolveIntent): Lili's verdict on an intent; the edge then tells the owner
  defp native_answer(st, %{"op" => "intent_resolve", "args" => a} = cmd) when is_map(a) do
    id = a["intent"]
    v = a["verdict"]
    i = is_binary(id) && Enum.find(st.proj_mod.rows(st.proj, "intents"), &(&1["id"] == id))
    cond do
      v not in ~w(happened did_not_happen unknown) -> {:refused, "verdict: happened|did_not_happen|unknown", st}
      !i -> {:refused, "unknown intent #{inspect(id)}", st}
      true ->
        p = %{"intent" => id, "outcome" => i["outcome"] || "unknown", "verdict" => v, "by" => "human", "note" => a["note"], "why" => nil}
        case do_append(st, [build(st, %{type: "intent.completed", node: i["node"], payload: p}, "hub")]) do
          {:ok, _, st} -> {:ok, st, put_in(cmd, ["args", "node"], a["node"] || i["node"])}
          {:error, e, st} -> {:refused, {:store_unavailable, e}, st}
        end
    end
  end

  # R44 (TS resultsrt.ts requestReview): a native topic turns request_review into a fresh
  # reviewer spawn (research, thinking high) and records the request on the result card.
  defp native_answer(st, %{"op" => "request_review", "args" => a} = cmd) when is_map(a) do
    rows = &st.proj_mod.rows(st.proj, &1)
    r = is_binary(a["result"]) && Enum.find(rows.("results"), &(&1["id"] == a["result"]))
    reqs = if r, do: dec_list(r["review_requests"]), else: []
    cond do
      !r -> {:refused, "unknown_result", st}
      Enum.any?(reqs, &(&1["state"] == "running")) -> {:refused, "review_running", st}
      true ->
        root = Enum.find(rows.("sessions"), &(&1["depth"] in [0, "0"] or &1["parent"] in [nil, ""]))
        name = review_name(r)
        sid = "s_" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))
        cid = cmd["id"] || sid
        req = %{"id" => cid, "reviewer" => sid, "model" => a["model"], "thinking" => "high", "at" => now_iso(), "state" => "running"}
        task = review_task(r, name, a)
        evs = [
          build(st, %{type: "session.spawned", node: sid, payload: %{"session" => %{"id" => sid, "name" => name, "parent" => root && root["id"], "depth" => 1, "kind" => "jcode", "status" => "starting", "role" => "reviewer", "mode" => "research"}}}, "hub"),
          build(st, %{type: "result.updated", node: r["node"], payload: %{"result" => r["id"], "patch" => %{"review_requests" => reqs ++ [req]}}, takeaway: "review requested for #{r["id"]}"}, "hub")
        ]
        case do_append(st, evs) do
          {:ok, _, st} ->
            {:ok, st, Map.merge(cmd, %{"op" => "spawn", "wire" => %{"session" => sid, "name" => name, "role" => "reviewer", "mode" => "research", "thinking" => "high", "model" => a["model"], "parent" => root && root["id"], "spawn" => %{"task" => task, "context" => "fresh", "mode" => "research"}}})}
          {:error, e, st} -> {:refused, {:store_unavailable, e}, st}
        end
    end
  end

  # row 101 (TS root.ts recovery_apply): the recovery checklist "Apply now" re-runs the commit of an
  # approved fix whose commit was interrupted; the hub owns the fix module on a native topic
  defp native_answer(st, %{"op" => "recovery_apply", "args" => a} = cmd) when is_map(a) do
    folder = topic_folder(st)

    cond do
      a["kind"] != "fix" -> {:refused, {:not_supported, "recovery_apply kind #{inspect(a["kind"])}"}, st}
      not is_binary(folder) -> {:refused, {:refused, "the topic has no folder"}, st}
      true ->
        {r, evs} = run_files(st, folder, a["node"] || cmd["node"], fn ctx -> Polianka.Tools.Files.apply_approved(ctx, a["ref"]) end)

        st =
          case evs != [] && do_append(st, evs) do
            {:ok, _, st} -> st
            {:error, e, st} -> Logger.warning("topic #{st.topic}: recovery_apply events not recorded: #{inspect(e)}"); st
            _ -> st
          end

        case r do
          {:ok, sha} -> {:done, st, cmd, %{"commit" => sha}}
          {:error, d} -> {:refused, {:refused, d}, st}
        end
    end
  end

  defp native_answer(st, cmd), do: {:ok, st, cmd}

  defp run_files(st, folder, session, fun) do
    key = {__MODULE__, :gate_events}
    Process.put(key, [])
    ctx = %{session_id: session, topic: st.topic, cwd: folder, repo: folder, present: fn -> true end,
            emit: fn type, node, payload, take -> Process.put(key, [{type, node, payload, take} | Process.get(key, [])]) end}

    r =
      try do
        fun.(ctx)
      rescue
        e -> {:error, "recovery action failed: #{Exception.message(e)}"}
      end

    evs = for {type, node, payload, take} <- Enum.reverse(Process.delete(key) || []),
              do: build(st, %{type: type, node: node, payload: payload, takeaway: take}, "hub")

    {r, evs}
  end

  defp dec_list(l) when is_list(l), do: l
  defp dec_list(s) when is_binary(s) and s != "", do: (case JSON.decode(s) do {:ok, l} when is_list(l) -> l; _ -> [] end)
  defp dec_list(_), do: []

  defp review_name(r) do
    base = r["series"] || (to_string(r["claim"]) |> String.downcase() |> String.replace(~r/[^a-z0-9 ]/, "") |> String.split() |> Enum.take(3) |> Enum.join("-"))
    base = if base in [nil, ""], do: "result", else: base
    String.replace(String.slice("review-" <> base, 0, 34), ~r/-+$/, "") <> "-" <> String.downcase(String.slice(r["id"], -4, 4))
  end

  defp review_task(r, name, a) do
    Enum.join([
      "You are an independent REVIEWER for one result card. You did not produce it; its author cannot see your work.",
      "Result #{r["id"]}: \"#{r["claim"]}\"  (key=#{r["key"]}, by session #{r["node"]})",
      "Focus from Lili: #{a["focus"] || "none"}",
      "",
      "Task: decide whether the claim follows from the evidence.",
      "1. Check each part of the claim against the artifacts. Open the files yourself; do not trust captions.",
      "2. Where cheap (< ~10 min compute), recompute key numbers or re-run the command in dev/sessions/#{name}/. You run read-only except dev/sessions/#{name}/ and /tmp. Never submit large jobs.",
      "3. Look for the usual failures: wrong split/data, cherry-picked examples, metric on the wrong subset, numbers that don't match the table, comparisons across different conditions.",
      "4. Write dev/sessions/#{name}/report.json: {\"schema\":\"polianka.review_report/1\",\"result\":\"#{r["id"]}\",\"verdict\":\"pass|pass_with_notes|fail\",\"reproduced\":\"yes|partial|no|not_attempted\",\"items\":[...],\"summary\":\"one line\"}. Every item cites evidence.",
      "5. Then end your turn. Do not post result cards or ask Lili questions. Your verdict is advisory; Lili decides."
    ], "\n")
  end

  # A spec/fix gate ask (TS root.ts moduleAnswer): the file module acts on the answer in the
  # topic folder; its events (build.gate, post.created, a ledger agreement) are recorded here
  # and its `deliver` text rides on the command (args "extra") to the session with the answer.
  defp gate_answer(st, ask, ans, cmd) do
    mod = get_in(ask, ["gate", "module"])
    folder = topic_folder(st)

    cond do
      Polianka.Root.Audit.audit(ask) != nil and is_binary(folder) ->
        # git runs in a task after the command is recorded (start_audit); never inline here
        {:ok, Map.put(st, :audit_next, {folder, ask, ans}), cmd}

      true ->
        gate_module_answer(st, ask, ans, cmd, mod, folder)
    end
  end

  defp start_audit(st, cmd, {folder, ask, ans}) do
    audit = Polianka.Config.get(:audit_module)
    t = Task.Supervisor.async_nolink(Polianka.Tasks, audit, :on_answer, [folder, ask, ans])
    Map.update(st, :audit_tasks, %{t.ref => cmd}, &Map.put(&1, t.ref, cmd))
  end

  defp audit_done(st, cmd, r) do
    deliver = (is_map(r) && r["deliver"]) || ""
    cmd = if deliver == "", do: cmd, else: put_in(cmd, ["args", "extra"], deliver)
    if st.native, do: send_native(st, cmd)
    st
  end

  defp gate_module_answer(st, ask, ans, cmd, mod, folder) do
    if mod in ["spec", "fix"] and is_binary(folder) do
      {r, evs} = run_gate(st, folder, mod, ask, ans)
      evs = evs ++ agreement_events(st, r, ask)

      st =
        case evs != [] && do_append(st, evs) do
          {:ok, _, st} -> st
          {:error, e, st} -> Logger.warning("topic #{st.topic}: gate events not recorded: #{inspect(e)}"); st
          _ -> st
        end

      deliver = r["deliver"] || ""
      cmd = if deliver == "", do: cmd, else: put_in(cmd, ["args", "extra"], deliver)
      {:ok, st, cmd}
    else
      {:ok, st, cmd}
    end
  end

  defp run_gate(st, folder, mod, ask, ans) do
    key = {__MODULE__, :gate_events}
    Process.put(key, [])

    ctx = %{session_id: ask["session"] || ask["node"], topic: st.topic, cwd: folder, repo: folder, present: fn -> true end,
            emit: fn type, node, payload, take -> Process.put(key, [{type, node, payload, take} | Process.get(key, [])]) end}

    r =
      try do
        case mod do
          "spec" -> Polianka.Tools.Files.on_spec_answered(ctx, ask, ans)
          "fix" -> Polianka.Tools.Files.on_fix_answered(ctx, ask, ans)
        end
      rescue
        e -> %{"outcome" => "failed", "deliver" => "(#{mod} action failed: #{Exception.message(e)})"}
      end

    evs = for {type, node, payload, take} <- Enum.reverse(Process.delete(key) || []),
              do: build(st, %{type: type, node: node, payload: payload, takeaway: take}, "hub")

    {r, evs}
  end

  defp agreement_events(st, %{"agreement" => a}, ask) when is_map(a) do
    entry = %{"id" => "L" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower), "type" => "agreement", "text" => a["text"], "tags" => a["tags"] || [],
              "links" => Enum.map(List.wrap(a["links"]), &%{"kind" => "ref", "ref" => &1}), "pinned" => true, "fields" => a["meta"] || %{},
              "source" => a["source"], "supersedes" => a["supersedes"], "status" => "active", "by" => a["by"], "created_at" => now_iso(), "ask" => ask["id"]}
    [build(st, %{type: "ledger.appended", node: ask["node"], payload: %{"kind" => "entry", "entry" => entry}, takeaway: "agreement: #{a["text"]}"}, "hub")]
  end

  defp agreement_events(_st, _r, _ask), do: []

  # Native topics: a new card from a session under an active delegation wakes the manager (TS
  # root.ts wakeForDelegatedCard). Delivered off-process via MFA so the server never blocks.
  defp wake_delegated(%{native: nil}, _fresh), do: :ok

  defp wake_delegated(st, fresh) do
    for %{"type" => "ask.created", "payload" => %{"id" => id}} <- fresh,
        ask = Enum.find(st.proj_mod.rows(st.proj, "asks"), &(&1["id"] == id)),
        ask != nil do
      Polianka.Bg.start("topic #{st.topic} wake_for_delegated_card", {Polianka.Core.ToolHandler.Tools, :wake_for_delegated_card, [st.proj, st.topic, ask, now_iso()]})
    end

    :ok
  end

  # R43/X10: a turn end or a human ledger write marks dev/ dirty; the repo's debouncer commits later and reports back
  # (TS root.ts devTouch: "turn end" -> reason auto, ledger writes -> reason ledger, node null)
  defp dev_touch(st, fresh) do
    with true <- Map.get(st, :native) != nil and Polianka.Config.get(:dev_autocommit),
         {reason, node} <- dev_trigger(fresh),
         f when is_binary(f) <- topic_folder(st),
         true <- File.dir?(Path.join(f, "dev")) do
      me = self()
      Polianka.Root.DevRepo.touch(f, reason, node, fn r -> send(me, {:dev_committed, r}) end)
    end
    :ok
  rescue
    _ -> :ok
  end

  defp topic_folder(st) do
    case Enum.find(st.proj_mod.rows(st.proj, "topics"), &(&1["id"] == st.topic)) do
      %{"folder" => f} when is_binary(f) and f != "" -> f
      _ -> nil
    end
  end


  # the edge routes answers by the card's class (access/action go to runtime handlers, not as text)
  @doc false
  def ask_record(ask) when is_map(ask),
    do: Map.take(ask, ~w(id session node irreversible_class access action action_req gate audit kind takeaway options))

end
