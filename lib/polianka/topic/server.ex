defmodule Polianka.Topic.Server do
  @moduledoc """
  The single writer of one topic (§3.2): appends events to the store, folds them into the projection,
  keeps the ingest ack state and the command queue (see Polianka.Topic for the public API).

  The callbacks here are one-line routes. The work lives in Polianka.Topic.Restore (start, checkpoint, fold),
  Polianka.Topic.Write (append path), Polianka.Topic.Effects (broadcasts after a fold), Polianka.Topic.CommandLog
  (commands of a native topic) and Polianka.Topic.NativeAnswer (answers the hub records itself).
  """
  use GenServer, restart: :transient
  require Logger

  alias Polianka.Commands.Parity
  alias Polianka.Topic
  alias Polianka.Topic.{CommandLog, Effects, Ingest, NativeAnswer, Restore, Tables, Tools, Write}

  # vsn 5: struct (vsn 4 was a plain map with the same keys, plus audit_next/audit_tasks once an audit ran)
  # vsn 6: `appends` (hub appends whose store call runs in a task, see Write.append/3)
  @vsn 6

  defmodule State do
    @moduledoc false
    @enforce_keys [:topic, :store, :store_name, :proj_mod, :ingest]
    defstruct [
      :topic,
      :store,
      :store_name,
      :proj_mod,
      :proj,
      :ingest,
      :host,
      :native,
      :tools,
      :audit_next,
      seq: 0,
      since_ckpt: 0,
      commands: %{},
      waiters: %{},
      snap_sha: %{},
      deleted: false,
      audit_tasks: %{},
      appends: %{},
      vsn: nil
    ]
  end

  def child_spec(opts) do
    # significant: a server that ends normally (idle stop, or stopped by a caller) ends the whole cell with it
    # (`auto_shutdown` of Topic.Cell), so no writer or queue is left behind without a server
    %{id: Polianka.Topic.Server, start: {__MODULE__, :start_link, [opts]}, restart: :transient, significant: true}
  end

  def start_link(opts) do
    topic = Keyword.fetch!(opts, :topic)

    GenServer.start_link(__MODULE__, opts,
      name: Topic.via(topic),
      hibernate_after: Polianka.Config.get(:hibernate_after_ms)
    )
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
        boot(new_state(topic))
    end
  end

  defp new_state(topic) do
    %State{
      topic: topic,
      store: Topic.store(),
      store_name: Polianka.Topic.Store.name(topic),
      proj_mod: Topic.projection(),
      ingest: Ingest.new(),
      vsn: @vsn
    }
  end

  # A store read error (timeout, store still :starting, down) is an init failure, never an
  # empty stream: coming up with a partial projection would later be checkpointed at a
  # higher seq and lose ext_seq dedup (review S4). The restart budget applies.
  # follow appends by other writers (edge link core, hub appends) so live pages update;
  # subscribe before the replay so nothing committed in between is missed
  defp boot(%{topic: topic} = st) do
    Restore.follow(st)

    try do
      {:ok,
       %{st | tools: Tools.new()}
       |> Restore.restore()
       |> tap(fn _ -> send(self(), :resume_open) end)
       |> Write.arm_catch_up()}
    catch
      {:store_unavailable, _} = e ->
        Logger.error("topic #{topic}: replay failed #{inspect(e)}")
        {:stop, e}
    end
  end

  @impl true
  def code_change(_old, st, _extra) when is_map(st) do
    st = if is_binary(Map.get(st, :topic)), do: Restore.store_backed(st), else: st
    {:ok, migrate(st)}
  end

  # a struct of an older vsn lacks the newer keys: rebuild it so they take their defaults
  defp migrate(%State{} = st) do
    st = State |> struct(Map.from_struct(st))
    %{st | vsn: @vsn, tools: st.tools || Tools.new()}
  end

  defp migrate(st) do
    State |> struct(Map.drop(st, [:conn, :ts_host, :hello, :ext_offline])) |> migrate()
  end

  @doc "Checkpoint row of the projection of `topic` (the bare topic key is the one of vsn <= 3)."
  defdelegate ckpt_key(topic), to: Restore

  # ---- agent tool calls, see Polianka.Topic.Tools
  defp tool_hooks do
    %{
      proj: & &1.proj,
      store: & &1.store_name,
      topic: & &1.topic,
      append: fn st, topic, events, rows ->
        if topic != st.topic do
          {:error, "tool for #{topic} ran in topic #{st.topic}"}
        else
          case Write.do_append(st, events, rows) do
            {:ok, _, st} -> {:ok, st}
            {:error, e, _} -> {:error, "event store: #{inspect(e)}"}
          end
        end
      end
    }
  end

  defp tools_result({:reply, reply, ts, st}), do: {:reply, reply, %{st | tools: ts}}
  defp tools_result({:noreply, ts, st}), do: {:noreply, %{st | tools: ts}}

  # ---------------------------------------------------------------- calls

  @impl true
  def handle_call({:tool, frame, sent_ms}, from, st),
    do: Tools.call({frame, st.topic, sent_ms}, from, st.tools, st, tool_hooks()) |> tools_result()

  def handle_call({:append, events}, from, st), do: Write.append(st, events, from)
  def handle_call({:import, events}, _from, st), do: Write.import(st, events)

  # shim for one release: a caller still running the code from before `projection_state` was served from the tables
  # sends `:projection` here. Answer as the new path does (a handle on the ready tables).
  def handle_call(:projection, _from, st) do
    case Topic.projection_handle(st.topic) do
      :miss -> {:reply, {:error, :no_topic}, st}
      hit -> {:reply, hit, st}
    end
  end

  def handle_call(:idle_stop, _from, st), do: Polianka.Topic.Idle.server_stop(st)
  def handle_call(:rebuild, _from, st), do: {:reply, :ok, Restore.rebuild(st)}
  def handle_call(:catch_up, _from, st), do: {:reply, :ok, Write.catch_up_tick(st)}
  def handle_call(:info, _from, st), do: {:reply, {:ok, info(st)}, st}
  def handle_call({:get_command, id}, _from, st), do: CommandLog.get(st, id)
  def handle_call({:await_command, id, timeout}, from, st), do: CommandLog.await(st, id, timeout, from)
  def handle_call({:command, attrs}, _from, st), do: CommandLog.command(st, attrs)
  def handle_call({:retry_command, id}, _from, st), do: CommandLog.retry(st, id)

  # ---- ext queries (hub query.py, core §7.7): the subset a root needs to run a topic

  def handle_call({:mark_seen, node}, from, st) when is_binary(node), do: mark_seen(st, node, from)
  def handle_call({:query, "search", args}, from, st) when is_map(args), do: search(st, args, from)
  def handle_call({:query, op, args}, from, st) when is_map(args), do: query_off(st, op, args, from)
  def handle_call({:query, op, args}, _from, st), do: {:reply, query(op, args, st), st}

  defp info(st) do
    %{
      topic: st.topic,
      seq: st.seq,
      host: st.host,
      # live presence: the native edge's link is up
      online: CommandLog.native_up?(Map.get(st, :native), st.topic),
      ack: Ingest.contiguous_high(st.ingest),
      commands: map_size(st.commands)
    }
  end

  # hub row 82 (TS last_seen node:<id>): remember how far a reader has seen a session; replies with
  # the previous mark (nil on a first visit) and the new one. Two store calls, so they run off-process (the reply
  # comes after the put: a reader sees its own mark) and a slow store never stalls the topic.
  defp mark_seen(st, node, from) do
    {store, name, seq} = {st.store, st.store_name, st.seq}
    offload(fn -> GenServer.reply(from, {:ok, mark_seen_rows(store, name, seq, node)}) end)
    {:noreply, st}
  end

  # A read of a projection table (sort, filter, page) is work per row, so it runs in a task over a snapshot of
  # the state it reads (seq, projection tables without the replay aux, the command map) and the topic goes on
  # taking writes. The answer is as of the moment of the call, the same as when the server ran it. A query that
  # raises answers an error to its caller instead of leaving it to time out.
  defp query_off(st, op, args, from) do
    snap = %{
      topic: st.topic,
      seq: st.seq,
      proj: %{st.proj | aux: %{}, errors: []},
      proj_mod: st.proj_mod,
      commands: st.commands
    }

    offload(fn -> GenServer.reply(from, query_answer(op, args, snap)) end)
    {:noreply, st}
  end

  defp query_answer(op, args, snap) do
    query(op, args, snap)
  rescue
    e ->
      Logger.error("topic query #{inspect(op)} on #{snap.topic} raised: #{Exception.message(e)}")
      {:error, "query_failed"}
  end

  defp offload(fun), do: Polianka.Topic.Offload.start(fun)

  defp mark_seen_rows(store, name, seq, node) do
    k = "seen:node:" <> node

    prev =
      case Restore.safe(fn -> store.meta_get(name, k) end) do
        {:ok, v} when is_integer(v) ->
          v

        {:ok, v} when is_binary(v) ->
          case Integer.parse(v) do
            {n, ""} -> n
            _ -> nil
          end

        _ ->
          nil
      end

    Restore.safe(fn -> store.meta_put(name, k, Integer.to_string(seq)) end)
    %{"prev" => prev, "seen" => seq}
  end

  # search asks another server: answer off-process so a slow index never stalls the topic
  defp search(st, args, from) do
    topic = st.topic
    Task.start(fn -> GenServer.reply(from, search_query(args, topic)) end)
    {:noreply, st}
  end

  @impl true
  def handle_cast({:cmd_result, pid, f}, st), do: CommandLog.on_result(st, pid, f)

  # what keeps the tables alive went down (the heir): the rows are still there when the owner holds them, else restore
  defp tables_down(st) do
    if Tables.intact?(st.topic) do
      Process.put(:tables_ref, Tables.watch())
      {:noreply, st}
    else
      {:stop, :tables_restarted, st}
    end
  end

  defp down(ref, why, st) do
    cond do
      ref == Process.get(:tables_ref) -> tables_down(st)
      is_map_key(st.audit_tasks, ref) -> {:noreply, NativeAnswer.audit_down(st, ref, why)}
      Write.append_task?(st, ref) -> Write.append_down(st, ref, why)
      true -> {:noreply, st}
    end
  end

  @impl true
  def handle_info({ref, r}, st) when is_reference(ref), do: NativeAnswer.audit_reply(st, ref, r)
  def handle_info({:DOWN, ref, :process, _pid, why}, st), do: down(ref, why, st)
  def handle_info({:append_done, ref, result}, st), do: Write.append_done(st, ref, result)
  def handle_info({:await_timeout, id, ref}, st), do: {:noreply, CommandLog.await_timeout(st, id, ref)}

  def handle_info(:topics_changed, st),
    do:
      (
        Effects.broadcast_topics_changed(System.monotonic_time(:millisecond))
        {:noreply, st}
      )

  # another writer committed to this topic: read what we have not folded, in store order
  def handle_info({:appended, topic, evs}, %{topic: topic} = st), do: {:noreply, appended(st, evs)}
  def handle_info({:appended, _, _}, st), do: {:noreply, st}

  def handle_info({:io_done, ref, key, result}, st),
    do: Tools.io_done(ref, key, result, st.tools, st, tool_hooks()) |> tools_result()

  def handle_info({:io_timeout, ref, key}, st),
    do: Tools.io_timeout(ref, key, st.tools, st, tool_hooks()) |> tools_result()

  def handle_info(:resubscribe, st),
    do:
      (
        Restore.follow(st)
        {:noreply, Write.catch_up(st)}
      )

  def handle_info({:persist_finished, done}, st), do: {:noreply, CommandLog.finish_persist(st, done)}
  def handle_info({:persist_finished, done, attempt}, st), do: {:noreply, CommandLog.finish_persist(st, done, attempt)}
  def handle_info({:dev_committed, r}, st), do: Write.dev_committed(st, r)

  def handle_info(:parity_tick, st), do: {:noreply, st |> tap(&Parity.tick/1) |> CommandLog.resume_open()}

  # folds foreign appends whose pubsub copy this server missed (topic_catch_up_s), then re-arms itself
  def handle_info(:catch_up_tick, st), do: {:noreply, st |> Write.catch_up_tick() |> Write.arm_catch_up()}

  def handle_info(:resume_open, st), do: {:noreply, CommandLog.resume_open(st)}
  def handle_info(_, st), do: {:noreply, st}

  defp appended(st, evs) do
    if Enum.any?(evs, &((&1["seq"] || 0) > st.seq)), do: Write.catch_up(st), else: st
  end

  @impl true
  def terminate(:tables_restarted, _st), do: :ok

  def terminate(_reason, st) do
    # the tables stop being the topic's answer (nobody folds events any more) until the next restore
    Tables.unready(st.topic)
    Restore.checkpoint(st)
  end

  # ---------------------------------------------------------------- queries and helpers

  @doc false
  defdelegate query(op, args, st), to: Polianka.Topic.Queries
  @doc false
  defdelegate search_query(args, topic), to: Polianka.Topic.Queries
  @doc false
  defdelegate search_query(args, topic, server), to: Polianka.Topic.Queries
  @doc false
  defdelegate dev_trigger(fresh), to: Effects
  # the edge routes answers by the card's class (access/action go to runtime handlers, not as text)
  @doc false
  defdelegate ask_record(ask), to: NativeAnswer
end
