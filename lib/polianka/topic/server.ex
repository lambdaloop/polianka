defmodule Polianka.Topic.Server do
  @moduledoc """
  The single writer of one topic (§3.2): appends events (hub- and ext-origin) to the store, folds them
  into the projection, tracks ext ack state, owns the live ext connection and the command queue
  (ws.py / hub.py semantics; see Polianka.Topic for the public API).

  Messages from `PoliankaWeb.ExtSocket` (all calls bounded by the socket):
    {:hello, pid, frame}            -> {:ok, welcome_frames} | {:error, code, reason}
    {:ext_events, pid, [env]}       -> {:ok, ack_seq}
    {:snapshot, pid, frame}         (cast)
    {:cmd_result, pid, frame}       (cast)
    {:conn_closed, pid, reason, bye_reason} (cast; also detected via monitor)
  The socket process receives {:ext_send, frame} and {:ext_close, code, reason}.
  """
  use GenServer, restart: :transient
  require Logger

  alias Polianka.Topic
  alias Polianka.Topic.Ingest
  alias Polianka.Topic.Transcript

  @vsn 1
  @checkpoint_every 200
  @gap_timeout_ms 30_000
  @slim_drop ~w(effective_access access sandbox prompt)

  def child_spec(opts) do
    %{id: Polianka.Topic.Server, start: {__MODULE__, :start_link, [opts]}, restart: :transient}
  end

  def start_link(opts) do
    topic = Keyword.fetch!(opts, :topic)
    GenServer.start_link(__MODULE__, opts, name: Topic.via(topic))
  end

  # ---------------------------------------------------------------- init / replay

  @impl true
  def init(opts) do
    topic = Keyword.fetch!(opts, :topic)
    cache_init(topic)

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
          conn: nil,
          host: nil,
          # edge name when the topic runs on an Elixir edge (topic.hello payload "native" => true)
          native: nil,
          # the ext host the topic had before an adopted (native) hello: its root may hello back (Polianka.Adopt.to_ts)
          ts_host: nil,
          hello: nil,
          ext_offline: false,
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
          {:ok, restore(st)}
        catch
          {:store_unavailable, _} = e ->
            Logger.error("topic #{topic}: replay failed #{inspect(e)}")
            {:stop, e}
        end
    end
  end

  @impl true
  def code_change(_old, st, _extra) when is_map(st) do
    if is_binary(st[:topic]), do: cache_init(st.topic)
    {:ok, st |> Map.put_new(:ts_host, nil) |> Map.put(:vsn, @vsn)}
  end

  # ---- read cache: public ETS table owned by this server (dies with it, so a restart rebuilds it lazily).
  # Registered under {:topic_ets, topic} in Polianka.Registry; Polianka.Topic.rows/slim_rows/row read it
  # directly and fall back to a GenServer.call when it is missing or has no entry. Entries are filled by this
  # process on first read after a fold and the whole table is cleared on every fold, so it is never stale.
  @doc false
  def cache_init(topic) do
    case Process.get(:rows_cache) do
      nil ->
        tab = :ets.new(:topic_rows_cache, [:set, :public, read_concurrency: true])
        Process.put(:rows_cache, tab)
        Registry.register(Polianka.Registry, {:topic_ets, topic}, tab)
        tab

      tab ->
        tab
    end
  end

  defp cache_clear, do: with(tab when tab != nil <- Process.get(:rows_cache), do: (try do :ets.delete_all_objects(tab) rescue ArgumentError -> :ok end))

  defp cached(key, fun) do
    case Process.get(:rows_cache) do
      nil ->
        fun.()

      tab ->
        v = fun.()
        try do
          :ets.insert(tab, {key, v})
        rescue
          ArgumentError -> :ok
        end

        v
    end
  end

  # drops the big columns but keeps the one flag the sidebar reads out of sandbox (access_pending)
  defp slim_row(r) do
    pending =
      case r["sandbox"] do
        %{} = m -> m["access_pending"] == true
        b when is_binary(b) and b != "" -> Regex.match?(~r/"access_pending":\s*true/, b)
        _ -> false
      end

    r = Map.drop(r, @slim_drop)
    if pending, do: Map.put(r, "sandbox", %{"access_pending" => true}), else: r
  end

  defp restore(st) do
    {seq, term} =
      case safe(fn -> st.store.checkpoint_get(st.store_name, st.topic) end) do
        {s, t} when is_integer(s) and is_map(t) -> {s, t}
        nil -> {0, %{}}
        e -> throw({:store_unavailable, e})
      end

    st = %{
      st
      | seq: seq,
        proj: Map.get(term, :proj) || st.proj_mod.new(),
        ingest: Map.get(term, :ingest) || Ingest.new(),
        host: Map.get(term, :host),
        native: Map.get(term, :native),
        ts_host: Map.get(term, :ts_host),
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

    st = replay(st, seq)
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

  defp save_ingest(st) do
    safe(fn -> st.store.checkpoint_put(st.store_name, ingest_key(st.topic), st.seq, st.ingest) end)
    st
  end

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
    cache_clear()
    st = %{st | proj: st.proj_mod.apply(st.proj, ev), seq: max(st.seq, ev["seq"] || st.seq)}

    case ev do
      %{"origin" => "ext", "ext_seq" => n} when is_integer(n) -> %{st | ingest: Ingest.note(st.ingest, n)}
      # a native hello (Topic.Create, Polianka.Adopt) routes commands to the edge; any other hello
      # (an ext root, e.g. the TS root relaunched by Adopt.to_ts) hands the topic back to that conn
      %{"type" => "topic.hello", "payload" => %{"host" => h} = p} ->
        if p["native"] == true do
          ts = if st.native == nil and st.host != h, do: st.host, else: Map.get(st, :ts_host)
          st |> Map.put(:ts_host, ts) |> Map.merge(%{host: h, native: p["edge"] || h})
        else
          st |> Map.put(:ts_host, nil) |> Map.merge(%{host: h, native: nil})
        end
      # tombstone (hub archive.py): the topic was deleted permanently; roots are refused with 4006
      %{"type" => "topic.deleted"} -> close_deleted(%{st | deleted: true})
      _ -> st
    end
  end

  # hub archive.py:188-198 delete_topic: the connected root is closed now with 4006 topic_deleted
  # (and dropped at once, so frames already queued on it cannot re-create rows)
  defp close_deleted(%{conn: {pid, ref}} = st) when is_pid(pid) do
    Process.demonitor(ref, [:flush])
    send(pid, {:ext_close, 4006, "topic_deleted"})
    %{st | conn: nil}
  end

  defp close_deleted(st), do: st

  @doc "50: the newest `ext_live` a root reported (TS stale.note_live): kept in the store meta for the topic head's stale chip."
  def ext_live_key, do: "ext_live"

  defp note_ext_live(st, sha) when is_binary(sha) do
    if Regex.match?(~r/^[0-9A-Za-z._-]{4,64}$/, sha) and function_exported?(st.store, :meta_put, 3) do
      safe(fn ->
        if st.store.meta_get(st.store_name, "ext_live") != {:ok, sha} do
          st.store.meta_put(st.store_name, "ext_live", sha)
          st.store.meta_put(st.store_name, "ext_live_at", DateTime.utc_now() |> DateTime.to_iso8601())
        end
      end)
    end
  end

  defp note_ext_live(_, _), do: :ok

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
      "node" => a["node"] || (st.hello && st.hello["node"]),
      "gen" => a["gen"] || (st.hello && st.hello["gen"]),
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

  defp do_append(st, []), do: {:ok, [], st}

  defp do_append(st, events) do
    case safe(fn -> st.store.append(st.store_name, st.topic, events, 10_000) end) do
      {:ok, seqs} when is_list(seqs) ->
        stored = Enum.zip_with(events, seqs, fn e, s -> Map.put(e, "seq", s) end) |> tap(fn _ -> Polianka.Latency.mark(:commit, events) end)
        # idempotent re-append returns already-assigned seqs; only fold new ones
        fresh = Enum.filter(stored, &(&1["seq"] > st.seq))
        st = Enum.reduce(fresh, st, &fold/2) |> tap(fn _ -> Polianka.Latency.mark(:fold, fresh) end)
        st = mark_delivered(st, fresh)
        st = maybe_checkpoint(%{st | since_ckpt: st.since_ckpt + length(fresh)})
        broadcast(st, fresh) |> tap(fn _ -> Polianka.Latency.mark(:pubsub, fresh) end)
        wake_delegated(st, fresh)
        dev_touch(st, fresh)
        {:ok, seqs, st}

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

  # hub.py watched_nodes: the topic's nodes a web page is viewing now
  defp watched_nodes(st) do
    nodes = MapSet.new(st.proj_mod.rows(st.proj, "sessions"), & &1["id"])
    mod = Application.get_env(:polianka, :presence, PoliankaWeb.Presence)

    if Code.ensure_loaded?(mod) and GenServer.whereis(mod) do
      for({node, _view} <- Map.keys(mod.views()), node in nodes, uniq: true, do: node) |> Enum.sort()
    else
      []
    end
  catch
    _, _ -> []
  end

  @doc false
  # archive.py topic_state (TopicStateFrame): sent only when the topic is archived or has archived sessions
  def topic_state(st) do
    top = Enum.find(st.proj_mod.rows(st.proj, "topics"), &(&1["id"] == st.topic)) || %{}
    archived = top["archived"] in [true, 1]
    arch_sess =
      st.proj_mod.rows(st.proj, "sessions")
      |> Enum.filter(&(&1["archived_at"] not in [nil, ""]))
      |> Enum.sort_by(&{&1["archived_at"], &1["id"]})
      |> Enum.map(& &1["id"])

    if archived or arch_sess != [], do: %{"t" => "topic_state", "archived" => archived, "archived_sessions" => arch_sess}
  catch
    _, _ -> nil
  end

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
    term = %{proj: st.proj, ingest: st.ingest, host: st.host, native: st.native, ts_host: Map.get(st, :ts_host), commands: st.commands, deleted: st.deleted}
    safe(fn -> st.store.checkpoint_put(st.store_name, st.topic, st.seq, term) end)
    %{st | since_ckpt: 0}
  end

  # ---------------------------------------------------------------- calls

  @impl true
  def handle_call({:append, events}, _from, st) do
    evs = Enum.map(events, &build(st, &1, "hub"))

    case do_append(st, evs) do
      {:ok, seqs, st} -> {:reply, {:ok, seqs}, st}
      {:error, e, st} -> {:reply, {:error, e}, st}
    end
  end

  def handle_call(:projection, _from, st), do: {:reply, {:ok, st.proj}, st}
  def handle_call({:rows, t}, _from, st) do
    cache_init(st.topic)
    t0 = System.monotonic_time(:microsecond)
    rows = cached({t, :full}, fn -> st.proj_mod.rows(st.proj, t) end)
    # > 50 ms is logged by Polianka.SlowLog
    :telemetry.execute([:polianka, :topic, :rows], %{us: System.monotonic_time(:microsecond) - t0}, %{topic: st.topic, table: t})
    {:reply, {:ok, rows}, st}
  end

  # page reads: rows without the big columns no page list shows (effective_access/access/sandbox/prompt are
  # most of a sessions table), dropped here so the reply copied to the caller stays small
  def handle_call({:rows, t, :slim}, _from, st) do
    cache_init(st.topic)
    {:reply, {:ok, cached({t, :slim}, fn -> Enum.map(st.proj_mod.rows(st.proj, t), &slim_row/1) end)}, st}
  end

  # one row by primary key, without copying the table
  def handle_call({:row, t, key}, _from, st) do
    # lazy: a hot-reloaded server keeps its old state and never runs init/code_change, so create the table here
    cache_init(st.topic)

    row =
      cached({t, {:row, key}}, fn ->
        if function_exported?(st.proj_mod, :row, 3),
          do: st.proj_mod.row(st.proj, t, key),
          else: Enum.find(st.proj_mod.rows(st.proj, t), &(&1["id"] == key))
      end)

    {:reply, {:ok, row}, st}
  end

  def handle_call(:info, _from, st) do
    {:reply,
     {:ok,
      %{
        topic: st.topic,
        seq: st.seq,
        host: st.host,
        connected: st.conn != nil,
        # live presence: a connected ext root, or the native edge's link is up
        online: st.conn != nil or native_up?(Map.get(st, :native)),
        gen: st.hello && st.hello["gen"],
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

      st.conn == nil and st.native == nil and not q ->
        {:reply, {:error, :offline_node}, st}

      true ->
        cmd = %{
          "id" => a["id"] || "c_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower),
          "op" => op,
          "args" => args,
          "node" => a["node"] || (st.hello && st.hello["node"]),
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
          if st.conn || st.native do
            mark_sent(cmd, st.hello && st.hello["gen"])
          else
            cmd
          end

        with {:ok, st, cmd} <- native_answer(st, cmd),
             :ok <- persist_cmd(st, cmd) do
            {audit, st} = Map.pop(st, :audit_next)

            cond do
              audit != nil -> :ok
              st.conn -> send_cmd(st, cmd)
              st.native -> send_native(st, cmd)
              true -> :ok
            end

            st = put_cmd(st, cmd)
            st = if audit, do: start_audit(st, cmd, audit), else: st
            {:reply, {:ok, cmd}, st}
        else
          # handled entirely by the hub (no edge round trip): recorded as done
          {:done, st, cmd, data} ->
            case persist_cmd(st, cmd) do
              :ok ->
                st = finish(put_cmd(st, cmd), cmd, "ok", nil, nil, data)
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

  # ---- ext connection

  def handle_call({:hello, pid, f}, _from, st) do
    topic_obj = f["topic"] || %{}
    host = f["host"] || topic_obj["host"]

    cond do
      st.deleted ->
        {:reply, {:error, 4006, "topic_deleted"}, st}

      st.host != nil and host != nil and host != st.host and not (st.native != nil and host == Map.get(st, :ts_host)) ->
        {:reply, {:error, 4004, "topic_host_conflict"}, st}

      true ->
        st = supersede(st, pid)
        ref = Process.monitor(pid)
        gen = f["gen"]
        node = topic_obj["root_session"] || f["node"]

        payload =
          %{
            "topic" => topic_obj |> Map.delete("project") |> Map.put("host", host),
            "host" => host,
            "hostname" => f["hostname"],
            "capabilities" => f["capabilities"] || [],
            "gen" => gen,
            "last_acked_seq" => f["last_acked_seq"],
            "proto" => f["proto"]
          }
          |> Map.merge(Map.take(f, ["ext_release", "root_mode", "ext_live"]))

        st = %{st | conn: {pid, ref}, host: host || st.host, hello: %{"gen" => gen, "node" => node}, ext_offline: false}
        ev = build(st, %{"type" => "topic.hello", "payload" => payload, "node" => node, "gen" => gen}, "hub")
        {_, _, st} = do_append(st, [ev])
        note_ext_live(st, f["ext_live"])

        # pending commands: queued ones resent with this gen; sent non-queueable ones are stale
        {pending, st} =
          Enum.reduce(Enum.sort_by(Map.values(st.commands), & &1["created_at"]), {[], st}, fn c, {acc, st} ->
            case {c["status"], c["queueable"]} do
              {"queued", _} ->
                pending_cmd(st, c, gen, acc)

              {"sent", true} ->
                pending_cmd(st, c, gen, acc)

              {"sent", _} ->
                {acc, finish(st, c, "failed", "stale_generation", nil, nil)}

              _ ->
                {acc, st}
            end
          end)

        welcome = %{
          "t" => "welcome",
          "hub_seq_high" => Ingest.contiguous_high(st.ingest),
          "server_time" => now_iso(),
          "watched" => watched_nodes(st),
          "pending_commands" => Enum.reverse(pending)
        }

        # ws.py:155-160: the archive/rename state follows welcome (the root resets on welcome)
        {:reply, {:ok, [welcome | List.wrap(topic_state(st))]}, st}
    end
  end

  # H41: a deleted topic refuses further frames even from a root still connected from before the delete
  def handle_call({:ext_events, _pid, _envs}, _from, %{deleted: true} = st), do: {:reply, {:error, :topic_deleted}, st}

  def handle_call({:ext_events, pid, envs}, _from, st) do
    if current?(st, pid) do
      now = System.monotonic_time(:millisecond)

      {evs, st} =
        Enum.reduce(envs, {[], st}, fn env, {acc, st} ->
          cond do
            not is_map(env) or env["topic"] != st.topic or not is_binary(env["id"]) or not is_binary(env["type"]) ->
              {acc, st}

            env["type"] == "topic.offline" and (env["gen"] == nil or env["gen"] == st.hello["gen"]) ->
              {[ext_event(st, env) | acc], %{st | ext_offline: true}}

            true ->
              Polianka.Health.Signals.note_event(st.topic, env["ts"], env["type"])
              {[ext_event(st, env) | acc], st}
          end
        end)

      evs = Enum.reverse(evs)

      with :ok <- put_event_transcripts(st, evs),
           {:ok, _, st} <- do_append(st, evs) do
        ing = Enum.reduce(evs, st.ingest, &Ingest.note(&2, &1["ext_seq"], now))
        {ing, _gap} = Ingest.declare_gap(ing, now, @gap_timeout_ms)
        st = save_ingest(%{st | ingest: ing})
        {:reply, {:ok, Ingest.contiguous_high(ing)}, st}
      else
        {:error, e, st} -> {:reply, {:error, e}, st}
        e -> {:reply, {:error, e}, st}
      end
    else
      {:reply, {:error, :not_current}, st}
    end
  end

  def handle_call({:stream, pid, f}, _from, st) do
    result =
      if current?(st, pid) do
        case f do
          %{"node" => node, "ev" => %{"type" => "message_end", "entries" => entries}} ->
            put_transcript(st, node, entries)

          _ -> :ok
        end
      else
        {:error, :not_current}
      end

    {:reply, result, st}
  end

  defp ext_event(st, env) do
    {payload, v} = upcast(env["type"], env["payload"] || %{}, env["v"] || 2)

    build(
      st,
      %{
        "id" => env["id"],
        "type" => env["type"],
        "node" => env["node"],
        "gen" => env["gen"],
        "ts" => env["ts"],
        "takeaway" => env["takeaway"],
        "class" => env["class"],
        "v" => v,
        "payload" => payload,
        "ext_seq" => env["seq"]
      },
      "ext"
    )
  end

  defp upcast(type, payload, v) do
    case Polianka.Protocol.Upcast.upcast(type, payload, v) do
      {p, v2} when is_map(p) -> {p, v2}
      {:ok, p, v2} -> {p, v2}
      p when is_map(p) -> {p, 2}
      _ -> {payload, v}
    end
  rescue
    _ -> {payload, v}
  end

  @impl true
  def handle_cast({:snapshot, pid, f}, st) do
    if current?(st, pid) and is_binary(f["node"] || (f["session"] || %{})["id"]) do
      session = f["session"] || %{}
      node = f["node"] || session["id"]
      payload = %{"session" => session, "transcript_tail" => f["transcript_tail"] || []}
      sha = :crypto.hash(:sha256, :erlang.term_to_binary(payload))

      if Map.get(st.snap_sha, node) == sha do
        {:noreply, st}
      else
        ev = build(st, %{"type" => "node.snapshot", "class" => "control", "node" => node, "payload" => payload}, "snapshot")
        case do_append_snapshot(st, node, payload, ev) do
          {:ok, _, st} -> {:noreply, %{st | snap_sha: Map.put(st.snap_sha, node, sha)}}
          {:error, e, st} ->
            Logger.error("topic #{st.topic}: snapshot not stored: #{inspect(e)}")
            {:noreply, st}
        end
      end
    else
      {:noreply, st}
    end
  end

  def handle_cast({:cmd_result, pid, f}, st) do
    case {current?(st, pid) or (is_nil(pid) and not is_nil(st.native)), Map.fetch(st.commands, f["id"])} do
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

  def handle_cast({:conn_closed, pid, reason, bye}, st), do: {:noreply, closed(st, pid, reason, bye)}

  defp do_append_snapshot(st, node, payload, event) do
    case put_transcript(st, node, payload["transcript_tail"]) do
      :ok -> do_append(st, [event])
      e -> {:error, e, st}
    end
  end

  defp put_event_transcripts(st, events) do
    Enum.reduce_while(events, :ok, fn
      %{"type" => "node.snapshot", "node" => node, "payload" => %{"transcript_tail" => entries}}, :ok ->
        case put_transcript(st, node, entries) do
          :ok -> {:cont, :ok}
          e -> {:halt, e}
        end

      _, :ok -> {:cont, :ok}
    end)
  end

  defp put_pull_result(st, %{"op" => "transcript_pull", "node" => node, "args" => args},
         %{"ok" => true, "data" => %{"entries" => entries}}) when is_list(entries) do
    since = if args["entry"], do: nil, else: args["since"] || :start
    put_transcript(st, node, entries, since)
  end

  defp put_pull_result(_, _, _), do: :ok

  defp put_transcript(st, node, entries, since \\ nil) do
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

  def handle_info({:DOWN, ref, :process, _pid, why}, st) when is_map_key(st, :audit_tasks) and is_map_key(st.audit_tasks, ref) do
    {cmd, rest} = Map.pop(st.audit_tasks, ref)
    Logger.error("topic #{st.topic}: audit answer task crashed: #{inspect(why, limit: 20)}")
    r = %{"outcome" => "failed", "deliver" => "(audit action failed: #{inspect(why, limit: 5)}; nothing was reverted)"}
    {:noreply, audit_done(%{st | audit_tasks: rest}, cmd, r)}
  end

  def handle_info({:DOWN, _ref, :process, pid, _}, st), do: {:noreply, closed(st, pid, "connection_lost", nil)}

  def handle_info({:await_timeout, id, ref}, st) do
    {mine, rest} = Enum.split_with(Map.get(st.waiters, id, []), fn {_, r} -> r == ref end)
    Enum.each(mine, fn {from, _} -> GenServer.reply(from, Map.fetch(st.commands, id) |> ok_or(:not_found)) end)
    {:noreply, %{st | waiters: Map.put(st.waiters, id, rest)}}
  end

  def handle_info(:topics_changed, st) do
    broadcast_topics_changed(System.monotonic_time(:millisecond))
    {:noreply, st}
  end

  # another writer committed to this topic: read what we have not folded, in store order
  def handle_info({:appended, topic, evs}, %{topic: topic} = st) do
    if Enum.any?(evs, &((&1["seq"] || 0) > st.seq)), do: {:noreply, catch_up(st)}, else: {:noreply, st}
  end

  def handle_info({:appended, _, _}, st), do: {:noreply, st}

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
        st = maybe_checkpoint(%{st | since_ckpt: st.since_ckpt + length(fresh)})
        broadcast(st, fresh) |> tap(fn _ -> Polianka.Latency.mark(:pubsub, fresh) end)
        wake_delegated(st, fresh)
        dev_touch(st, fresh)
        catch_up(st)
    end
  end

  @impl true
  def terminate(_reason, st), do: checkpoint(st)

  # ---------------------------------------------------------------- queries

  @max_limit 500
  @rank %{"urgent" => 4, "high" => 3, "normal" => 2, "low" => 1}

  @doc false
  def query(_op, args, _st) when not is_map(args), do: {:error, "invalid_args"}

  def query("inbox", args, st) do
    state = args["state"] || "open"

    if (args["scope"] || "topic") in ["topic", "project", "all"] do
      items =
        st.proj_mod.rows(st.proj, "inbox_items")
        |> Enum.filter(&(&1["topic"] == st.topic))
        |> Enum.map(&inbox_item/1)
        |> Enum.filter(fn i -> state == "all" or i["state"] == state end)
        |> Enum.sort_by(&{-Map.get(@rank, &1["priority"], 0), -(&1["score"] || 0), &1["created_at"] || ""})
        |> Enum.take(limit(args, 50))

      {:ok, %{"items" => items}}
    else
      {:error, "invalid_args"}
    end
  rescue
    _ -> {:error, "invalid_args"}
  end

  # D123 (TS query.py stale_topics): the deploy post notes the live release, then lists this core's topics still on another one
  def query("stale_topics", args, st) do
    live = if is_binary(args["live"]) and args["live"] != "", do: args["live"], else: stored_live(st)
    if live, do: note_ext_live(st, live)

    topics =
      st.proj_mod.rows(st.proj, "topics")
      |> Enum.filter(&(&1["online"] in [1, true] and live != nil and &1["ext_release"] != live))
      |> Enum.map(&%{"id" => &1["id"], "name" => &1["name"], "ext_release" => &1["ext_release"], "root_mode" => &1["root_mode"]})

    {:ok, %{"live" => live, "topics" => topics}}
  end

  # TS query.py digest: what changed since `since` (rowid; nil = last 24 h)
  def query("digest", args, st) do
    since = int_arg(args["since"])
    names = Map.new(st.proj_mod.rows(st.proj, "sessions"), &{&1["id"], &1["title"] || &1["name"]})

    case PoliankaWeb.Read.PagesC.events(st.topic, since, 2_000) do
      {:ok, evs} -> {:ok, PoliankaWeb.Read.PagesC.build(evs, names, since)}
      {:error, e} -> {:error, "digest: #{inspect(e)}"}
    end
  rescue
    _ -> {:error, "invalid_args"}
  end

  # TS query.py metrics: 14 daily counts of this topic (`cost` adds the topic's spend)
  def query("metrics", args, st) do
    tabs = Map.new(~w(sessions results asks ledger_entries), &{&1, st.proj_mod.rows(st.proj, &1)})
    data = %{"scope" => "topic:#{st.topic}", "days" => PoliankaWeb.Read.PagesB.series(tabs, 14, Date.utc_today())}

    data =
      if "cost" in List.wrap(args["names"]) do
        t = Enum.find(st.proj_mod.rows(st.proj, "topics"), &(&1["id"] == st.topic)) || %{}
        Map.put(data, "cost", %{"topic" => st.topic, "cost_usd" => t["cost_usd"] || 0})
      else
        data
      end

    {:ok, data}
  rescue
    _ -> {:error, "invalid_args"}
  end

  # TS query.py ledger: raw entries after rowid cursor `since`, oldest first
  def query("ledger", args, st) do
    since = int_arg(args["since"]) || 0

    lines =
      st.proj_mod.rows(st.proj, "ledger_entries")
      |> Enum.filter(&((&1["event_rowid"] || 0) > since))
      |> Enum.sort_by(&(&1["event_rowid"] || 0))

    cursor = case List.last(lines) do nil -> since; l -> l["event_rowid"] end
    {:ok, %{"entries" => lines, "cursor" => Integer.to_string(cursor)}}
  end

  # hub rows 90/103: the command queue as a read (newest first); `node`, `status` (list), `ids` (command or
  # idem keys, whatever the status) and `limit` filter. A row keeps what a message bubble reads: its idem key,
  # the edge's delivery mark, its error, and whether the edge queued it (`queued`, from the edge's reply).
  def query("commands", args, st) when is_map(args) do
    want = List.wrap(args["status"] || ["queued", "sent"])
    ids = if args["ids"], do: MapSet.new(List.wrap(args["ids"])), else: nil

    cmds =
      st.commands
      |> Map.values()
      |> Enum.filter(&((args["node"] == nil or &1["node"] == args["node"]) and (want == ["all"] or &1["status"] in want) and
                         (ids == nil or MapSet.member?(ids, &1["id"]) or MapSet.member?(ids, &1["idem_key"]))))
      |> Enum.sort_by(&(&1["created_at"] || ""), :desc)
      |> Enum.take(limit(args, 50))
      |> Enum.map(&command_row/1)

    {:ok, %{"commands" => cmds}}
  end

  def query("seen", %{"node" => n}, st) when is_binary(n), do: {:ok, %{"ok" => true, "rowid" => st.seq}}
  def query("seen", _, _), do: {:error, "invalid_args"}
  def query(_, _, _), do: {:error, "not_supported"}

  defp command_row(c) do
    c
    |> Map.take(["id", "node", "op", "args", "status", "created_at", "sent_at", "actor", "idem_key", "delivered", "error", "queueable"])
    |> Map.put("queued", get_in(c, ["data", "queued"]) == true)
  end

  # TS query.py search: ranked hits (topic scope by default) from the search index
  @doc false
  def search_query(args, topic, server \\ Polianka.Search) do
    scope = args["scope"] || "topic"
    lim = case args["limit"] do n when is_integer(n) and n > 0 -> min(n, 50); _ -> 10 end
    opts = [limit: lim, server: server] ++ if(scope in ["topic", "project"], do: [topic: topic], else: [])

    case Polianka.Search.search(to_string(args["query"] || ""), opts) do
      {:ok, res} ->
        hits = Enum.map(res[:hits] || res["hits"] || [], &Map.new(~w(kind doc_id node topic ts title snippet)a, fn k -> {Atom.to_string(k), &1[k] || &1[Atom.to_string(k)]} end))
        {:ok, %{"hits" => hits, "total" => res[:total] || res["total"] || length(hits)}}

      {:error, e} -> {:error, "search: #{inspect(e)}"}
      other -> {:error, "search: #{inspect(other)}"}
    end
  catch
    :exit, _ -> {:error, "search: unavailable"}
  end

  defp int_arg(n) when is_integer(n) and n >= 0, do: n
  defp int_arg(s) when is_binary(s), do: (case Integer.parse(s) do {n, ""} when n >= 0 -> n; _ -> nil end)
  defp int_arg(_), do: nil

  defp stored_live(st) do
    case safe(fn -> st.store.meta_get(st.store_name, "ext_live") end) do
      {:ok, v} when is_binary(v) -> v
      _ -> nil
    end
  end

  defp limit(args, d) do
    case args["limit"] do
      n when is_integer(n) and n > 0 -> min(n, @max_limit)
      _ -> d
    end
  end

  defp inbox_item(r) do
    r =
      Enum.reduce(["why", "suggested", "moved_why"], r, fn k, r ->
        case r[k] do
          v when is_binary(v) ->
            case JSON.decode(v) do
              {:ok, d} -> Map.put(r, k, d)
              _ -> r
            end

          _ ->
            r
        end
      end)

    Map.merge(r, %{"priority" => r["floor_priority"] || r["priority"], "snoozed" => false, "snoozed_until" => nil})
  end

  # ---------------------------------------------------------------- helpers

  defp ok_or({:ok, v}, _), do: {:ok, v}
  defp ok_or(:error, e), do: {:error, e}

  defp current?(%{conn: {p, _}}, pid), do: p == pid
  defp current?(_, _), do: false

  defp command_flags(op, args) do
    meta = Map.get(Polianka.Protocol.Generated.ops(), op, %{})
    q = if op == "rpc", do: get_in(args, ["rpc", "type"]) in ["prompt", "follow_up"], else: meta[:q] == true
    {q, meta[:d] == true}
  end

  defp mark_sent(c, gen), do: Map.merge(c, %{"status" => "sent", "gen" => gen, "sent_at" => now_iso()})

  defp pending_cmd(st, c, gen, acc) do
    if !c["durable"] && is_binary(c["expires_at"]) &&
         DateTime.compare(DateTime.from_iso8601(c["expires_at"]) |> elem(1), DateTime.utc_now()) == :lt do
      # X7: hub.py expire_commands emits command.expired for a lapsed non-durable queued command
      ev = build(st, %{"type" => "command.expired", "node" => c["node"], "payload" => %{"cmd" => c["id"], "op" => c["op"], "node" => c["node"]},
                       "takeaway" => "queued #{c["op"]} expired"}, "hub")
      {_, _, st} = do_append(st, [ev])
      {acc, finish(st, c, "failed", "expired", nil, nil)}
    else
      c = mark_sent(c, gen)

      case persist_cmd(st, c) do
        :ok -> {[cmd_frame(c, nil) | acc], put_cmd(st, c)}
        {:error, e} ->
          Logger.error("topic #{st.topic}: command dispatch deferred: #{inspect(e)}")
          {acc, st}
      end
    end
  end

  defp cmd_frame(c, gen) do
    %{
      "t" => "cmd",
      "id" => c["id"],
      "gen" => gen,
      "node" => c["node"],
      "op" => c["op"],
      "args" => c["args"],
      "actor" => c["actor"],
      "via" => c["via"],
      "created_at" => c["created_at"]
    }
  end

  defp send_cmd(%{conn: {pid, _}, hello: h}, c) do
    send(pid, {:ext_send, cmd_frame(c, h["gen"])})
  end

  # Native topics (§7): the command goes to the Elixir edge over EdgeLink. Core.command is durable
  # and async; a task polls its status and reports back through the same :cmd_result cast as ext.
  defp send_native(st, c) do
    edge = st.native
    me = self()
    sender = Application.get_env(:polianka, :native_command_sender, &__MODULE__.native_command/3)

    frame = %{"op" => c["op"], "node" => c["node"], "topic" => st.topic, "args" => c["args"], "actor" => c["actor"]}
    # a native rewrite (request_review -> spawn) carries extra top-level edge fields in "wire"
    frame = if is_map(c["wire"]), do: Map.merge(frame, c["wire"]), else: frame

    Polianka.Bg.start("topic #{st.topic} native command #{c["id"]}", fn ->
      f =
        try do
          case sender.(edge, c["id"], frame) do
            {:ok, r} when is_map(r) -> %{"ok" => r["accepted"] != false, "error" => r["error"], "data" => r}
            {:ok, r} -> %{"ok" => true, "data" => r}
            # the edge has the command (durably) but has not answered yet: a message is queued there and
            # applied in order, never "not sent"; only the hub's wait for the answer ran out
            {:error, "timeout"} ->
              if Polianka.Edge.Runtime.message_cmd?(frame),
                do: %{"ok" => true, "data" => %{"accepted" => true, "queued" => true, "detail" => "queued: the edge has not confirmed yet, it applies the message in order"}},
                else: %{"ok" => false, "error" => "timeout"}
            {:error, e} -> %{"ok" => false, "error" => to_string_err(e)}
          end
        catch
          k, e -> %{"ok" => false, "error" => "native_crash: #{inspect({k, e})}"}
        end

      GenServer.cast(me, {:cmd_result, nil, Map.put(f, "id", c["id"])})
    end)

    :ok
  end

  defp to_string_err(e) when is_binary(e), do: e
  defp to_string_err(e) when is_atom(e), do: Atom.to_string(e)
  defp to_string_err(e), do: inspect(e)

  @doc false
  # Default native sender: enqueue on EdgeLink.Core and poll until applied/failed/expired (30 s).
  def native_command(edge, id, frame, timeout \\ 30_000) do
    core = Polianka.EdgeLink.Core

    case core.command(edge, "topic:" <> id, frame, timeout) do
      # a resume answers with its first start (the edge waits up to 30 s for it)
      {:ok, _} -> poll_native(core, "topic:" <> id, System.monotonic_time(:millisecond) + if(frame["op"] == "resume", do: max(timeout, 45_000), else: timeout), 5)
      other -> {:error, other}
    end
  end

  # backoff 5, 10, 20 ... 100 ms: a command the edge applies in a few ms is reported in a few ms
  defp poll_native(core, idem, deadline, wait) do
    case core.command_status(idem) do
      %{"status" => "applied", "result" => r} ->
        {:ok, r}

      %{"status" => s} = r when s in ["failed", "expired"] ->
        {:error, (is_map(r["result"]) && r["result"]["error"]) || s}

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          {:error, "timeout"}
        else
          Process.sleep(wait)
          poll_native(core, idem, deadline, min(wait * 2, 100))
        end
    end
  end

  defp put_cmd(st, c), do: %{st | commands: Map.put(st.commands, c["id"], c)}

  defp persist_cmd(st, c) do
    safe(fn -> st.store.entity_put(st.store_name, "hub_command", c["id"], st.topic, c) end)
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
        %{put_cmd(st, done) | waiters: waiters}

      {:error, e} ->
        Logger.error("topic #{st.topic}: retrying command result persistence: #{inspect(e)}")
        Process.send_after(self(), {:persist_finished, done}, 1_000)
        put_cmd(st, %{done | "status" => "persisting"})
    end
  end

  defp supersede(%{conn: {old, ref}} = st, pid) when old != pid do
    Process.demonitor(ref, [:flush])
    send(old, {:ext_close, 4001, "superseded"})
    Polianka.Health.Signals.note_supersede(st.topic)
    requeue(%{st | conn: nil})
  end

  defp supersede(%{conn: {_, ref}} = st, _pid) do
    Process.demonitor(ref, [:flush])
    %{st | conn: nil}
  end

  defp supersede(st, _), do: st

  defp requeue(st) do
    Enum.reduce(Map.values(st.commands), st, fn
      %{"status" => "sent", "queueable" => true} = c, st -> put_cmd(st, %{c | "status" => "queued"})
      _, st -> st
    end)
  end

  defp closed(st, pid, reason, bye) do
    if current?(st, pid) do
      {_, ref} = st.conn
      Process.demonitor(ref, [:flush])
      st = %{st | conn: nil}

      st =
        if st.ext_offline do
          st
        else
          ev = build(st, %{"type" => "topic.offline", "payload" => %{"reason" => bye || reason}}, "hub")
          {_, _, st} = do_append(st, [ev])
          st
        end

      Enum.reduce(Map.values(st.commands), st, fn
        %{"status" => "sent", "queueable" => true} = c, st -> put_cmd(st, %{c | "status" => "queued"})
        %{"status" => "sent"} = c, st -> finish(st, c, "failed", if(reason == "idle_timeout", do: "timeout", else: "connection_lost"), nil, nil)
        _, st -> st
      end)
      |> checkpoint()
    else
      st
    end
  end

  defp native_up?(nil), do: false

  defp native_up?(edge) do
    case Polianka.EdgeLink.Core.edges(Application.get_env(:polianka, :edge_core, Polianka.EdgeLink.Core)) do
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
  defp native_answer(%{conn: c} = st, cmd) when c != nil, do: {:ok, st, cmd}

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
    audit = Application.get_env(:polianka, :audit_module, Polianka.Root.Audit)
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
    with true <- Map.get(st, :native) != nil and Application.get_env(:polianka, :dev_autocommit, true),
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
