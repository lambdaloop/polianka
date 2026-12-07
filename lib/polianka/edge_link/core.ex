defmodule Polianka.EdgeLink.Core do
  @moduledoc """
  Core side of the edge link: the single writer that decides on every edge event (spike
  finding 7: concurrent flushes from an old and a new connection after a partition duplicated
  events when each connection checked and inserted on its own).

  * Per-edge seq: the highest contiguous edge seq applied, persisted in core.db meta
    (`edge_seq:<edge>`). Frames at or below it are duplicates (re-acked), a gap stops the batch.
  * Dedupe by event id (edge ULID): `Polianka.EventStore.append/4` is idempotent on `"id"`, so a
    crash between the append and the seq write only costs a re-ack, never a duplicate.
  * Order: core's own per-topic seq from the store, never edge clocks.
  * Ownership: entity `session_owner/<sid>`; the first edge to send for a session claims it, a
    different edge gets a `nack` (the seq still advances so the outbox drains).
  * Commands (core -> edge, §9 Lili's commands): `command.created` events on the topic
    `_cmd:<edge>` (`Polianka.EdgeLink.CmdLog`), sent in a `cmds` frame and resent on every
    (re)connect until the edge appends `command.result`. The edge dedupes by command id, so
    delivery is exactly once; a result is announced on PubSub `"cmd:<id>"`. Records path (spec c13): with
    the `adhoc` switch on `_cmd:<edge>` at `"new"`, each command is also an `adhoc` request with the same id
    and its result is recorded on it (`Polianka.Records.Requests.Fill`); a failed record write is logged and
    the log alone carries on. `"shadow"` compares on load, rollback loads `Fill.old_queue/3`.
  * Transcript (`Polianka.EdgeLink.Native`): appended jcode session events (user, text_done,
    tool_done) become `transcript_entry` entities and a live `"stream:"` frame.
  * Policy snapshot (meta `edge_policy`) pushed on connect and on change; `fresh_check` asks
    from the edge for irreversible classes are answered from the current policy.

  * Lazy blobs (§9): edge events reference attachments by `{sha256, size}`; the bytes stay on
    the edge until `fetch_blob/3` needs them. One `blob_get` per hash is in flight (concurrent
    callers wait on the same fetch), the reply is checked against the hash, stored with
    `Polianka.Blobs` and the fetch fails with `:timeout` after `timeout` ms.

  Connections (`PoliankaWeb.EdgeSocket.Conn`) register here; a newer connection of the same
  edge supersedes the old one, but frames already sent by the old one still go through this
  writer, so they are applied exactly once.
  """
  use GenServer
  require Logger
  alias Polianka.EdgeLink.CmdLog
  alias Polianka.EdgeLink.GrantFold
  alias Polianka.EventStore
  alias Polianka.Records.{Requests, Switch}
  alias Polianka.Records.Requests.Fill

  @timeout 15_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def register(edge, pid, core \\ __MODULE__), do: call(core, {:register, edge, pid})

  @doc """
  `register/3` with what the edge said in its hello: `"host_id"` (its machine) and `"blob_dir"`.
  An edge on core's machine has its blobs read from that dir (`Polianka.Locality.blob_dir/1`).
  """
  def register(edge, pid, core, info), do: call(core, {:register, edge, pid, info})
  def events(edge, items, core \\ __MODULE__), do: call(core, {:events, edge, items})
  @doc "Like `events/3` but returns at once: the `ack` frame arrives at `reply_to` as `{:edge_push, frame}`."
  def events_async(edge, items, reply_to, core \\ __MODULE__),
    do: GenServer.cast(core, {:events, edge, items, reply_to})

  def check(edge, f, core \\ __MODULE__), do: call(core, {:check, edge, f})

  @doc "Queue a command for `edge`; delivered exactly once, not applied after `ttl_ms`."
  def command(edge, idem_key, cmd, ttl_ms, core \\ __MODULE__), do: call(core, {:command, edge, idem_key, cmd, ttl_ms})
  def command_status(idem_key, core \\ __MODULE__), do: call(core, {:command_status, idem_key})
  def put_policy(policy, core \\ __MODULE__), do: call(core, {:policy, policy})

  def owner(sid, core \\ __MODULE__) do
    case mirror(core) do
      %{store: store} ->
        try do
          owner_in(store, sid)
        rescue
          _ -> call(core, {:owner, sid})
        catch
          :exit, _ -> call(core, {:owner, sid})
        end

      _ ->
        call(core, {:owner, sid})
    end
  end

  @doc "`%{edge => %{up: bool, since: ms}}` for the partition banner (\"ws1 offline since ...\")."
  def edges(core \\ __MODULE__) do
    case mirror(core) do
      %{status: status} -> status
      _ -> call(core, :edges)
    end
  end

  # The core's read-only mirror (store + edge status), an ETS table named after the core, so
  # readers never queue behind the writer. nil when there is none (core given as a pid, not up).
  defp mirror(core) when is_atom(core) do
    case :ets.lookup(mirror_table(core), :m) do
      [{:m, m}] -> m
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp mirror(_), do: nil
  defp mirror_table(core), do: Module.concat(core, Mirror)

  defp open_mirror(st) do
    with {:registered_name, name} when is_atom(name) <- Process.info(self(), :registered_name),
         t = mirror_table(name),
         true <- :ets.whereis(t) == :undefined do
      :ets.new(t, [:named_table, :protected, :set, read_concurrency: true])
    end

    publish(st)
  end

  defp publish(st) do
    case Process.info(self(), :registered_name) do
      {:registered_name, name} when is_atom(name) ->
        :ets.insert(mirror_table(name), {:m, %{store: st.store, status: st.status}})

      _ ->
        :ok
    end

    st
  rescue
    ArgumentError -> st
  end

  # a repeated idem_key answers with the stored status; a new command is logged, then pushed to the edge
  defp create_command(st, edge, idem_key, c) do
    st = if map_size(st.cmds) > 2_000, do: %{st | cmds: CmdLog.prune(st.cmds)}, else: st

    case st.cmds do
      %{^idem_key => old} -> {:reply, {:ok, old["status"]}, st}
      _ -> store_command(st, edge, idem_key, c)
    end
  end

  defp store_command(st, edge, idem_key, c) do
    case CmdLog.create(st.store, c) do
      {:ok, _} ->
        if cmd_mode(st.store, edge) == "new", do: records(edge, :ok, fn -> submit_record(st.store, edge, c) end)
        push_cmds(st, edge, [c])
        {:reply, {:ok, "pending"}, %{st | cmds: Map.put(st.cmds, idem_key, c)}}

      e ->
        {:reply, {:error, {:store, e}}, st}
    end
  end

  # records path: the command as an `adhoc` request, same id; a failure leaves the log as the only copy
  defp submit_record(store, edge, c) do
    case Requests.submit(store, "hub", Fill.kind(), c["id"], Fill.fields(edge, c)) do
      {:ok, _} = ok ->
        ok

      {:error, why} = e ->
        Logger.warning("cmd #{c["id"]} edge #{edge}: adhoc record not written (#{inspect(why)}), log only")
        e
    end
  end

  defp push_cmds(st, edge, cmds) do
    with {pid, _} <- st.conns[edge], do: send(pid, {:edge_push, CmdLog.frame(cmds)})
  end

  defp broadcast_result(id, done),
    do: Phoenix.PubSub.broadcast(Polianka.PubSub, "cmd:" <> id, {:command_result, id, done})

  defp new_cmd(edge, idem_key, cmd, ttl),
    do: %{
      "edge" => edge,
      "id" => idem_key,
      "cmd" => cmd,
      "created_ms" => now(),
      "expires_at" => now() + ttl,
      "status" => "pending"
    }

  @doc """
  Make the blob `sha` available in core: `{:ok, sha}` at once if core has it, otherwise fetch it
  from `edge` over the link (deduplicated by hash). Errors: `:timeout`, `{:offline, edge}`,
  `:hash_mismatch`, `{:edge, reason}`. Options: `timeout` (ms, default 30 s), `core`.
  """
  def fetch_blob(edge, sha, opts \\ []) do
    core = opts[:core] || __MODULE__
    t = opts[:timeout] || 30_000
    GenServer.call(core, {:fetch_blob, edge, sha, t}, t + 5_000)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {r, _} -> {:error, {:down, r}}
  end

  @doc """
  Answer a `tool_req` frame from `edge`: `Polianka.Tools.Dispatch.handle/2` runs in a task
  (never in this writer's loop) and the `tool_res` (same req_id) is pushed to `reply_to` as
  `{:edge_push, res}`. Tools are idempotent on req_id, so resends are harmless. When the
  topic cannot answer (down, timeout) the reply carries `"retry" => true` and the edge keeps
  a durable frame queued. Options: `:timeout` (ms; unset lets `Tools.Dispatch` pick its default, longer for hub_send/hub_session).
  """
  def tool_req(edge, frame, reply_to, opts \\ [])

  # edge-only nodes: topic rows (Locality.topic_rows/3), topic create with host = the authenticated `edge` (7b)
  def tool_req(edge, %{"tool" => t} = frame, reply_to, opts) when t in ["_topic_rows", "_topic_create"] do
    Polianka.Bg.start("core " <> t, fn -> Polianka.EdgeLink.TopicCreate.push(reply_to, edge, frame, opts) end)
    :ok
  end

  # a topic's declared hub release action (hot-reload, restart, deploy) runs here, with core's node name and cookie;
  # its verdict is asked for the same way (_hub_run_status: a topic that lost the reply, or restarted)
  def tool_req(edge, %{"tool" => t} = frame, reply_to, opts) when t in ["_hub_run", "_hub_run_status"] do
    Polianka.Bg.start("core _hub_run", fn -> Polianka.EdgeLink.HubRun.push(reply_to, edge, frame, opts) end)
    :ok
  end

  def tool_req(edge, frame, reply_to, opts) do
    run = fn ->
      res =
        try do
          Polianka.Tools.Dispatch.handle(frame, edge: edge, timeout: opts[:timeout])
        catch
          :exit, r ->
            Polianka.Tools.to_res_frame(frame["req_id"], {:error, "core tools unavailable: #{inspect(r, limit: 5)}"})
            |> Map.put("retry", true)
        end

      send(reply_to, {:edge_push, res})
    end

    Polianka.Bg.start("core tool push", run)
    :ok
  end

  @doc "The edge whose events referenced blob `sha` (`%{\"sha256\", \"size\"}`), or nil."
  def blob_source(sha, core \\ __MODULE__), do: call(core, {:blob_source, sha})

  @doc """
  Edges to ask for blob `sha`: the recorded source, else every connected edge. Events stored
  before attachment refs were recorded (`"blob" => "sha256:…"`) have no source, so a reader
  still finds bytes that stayed on the edge that uploaded them.
  """
  def blob_sources(sha, core \\ __MODULE__), do: call(core, {:blob_sources, sha})

  @doc false
  def blob_reply(edge, f, core \\ __MODULE__), do: GenServer.cast(core, {:blob_reply, edge, f})

  defp call(core, msg) do
    GenServer.call(core, msg, @timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {r, _} -> {:error, {:down, r}}
  end

  # ---------------------------------------------------------------- server

  @vsn 4

  defmodule State do
    @moduledoc false
    @enforce_keys [:store, :blob_opts]
    defstruct [
      :store,
      :blob_opts,
      :policy,
      :retry_ms,
      vsn: 4,
      seqs: %{},
      conns: %{},
      status: %{},
      blobs: %{},
      edge_info: %{},
      cmds: %{},
      cmd_loaded: [],
      grant_cache: nil
    ]
  end

  @impl true
  def init(opts) do
    store = Keyword.get(opts, :store, EventStore)
    bopts = Keyword.merge([store: store], Keyword.get(opts, :blob_opts, []))
    # policy nil = not loaded yet: never default it to %{} on a store error (review B2), and do
    # not block init on a store that is still :starting (lock_wait up to 120 s).
    st = %State{store: store, blob_opts: bopts, retry_ms: Polianka.Config.get(:edge_link_retry_ms)}
    {:ok, open_mirror(st), {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, st) do
    st = load_policy(st)
    warm_grants(st)
    grant_sync_tick()
    {:noreply, st}
  end

  @impl true
  def code_change(_old, %State{} = st, _extra) do
    # struct/2 over the old struct fills fields added since (grant_cache) with their defaults
    {:ok, State |> struct(st |> Map.from_struct() |> Map.put(:vsn, @vsn)) |> open_mirror()}
  end

  def code_change(_old, %{} = st, _extra) do
    old =
      st
      |> Map.put(:vsn, @vsn)
      |> Map.put_new(:retry_ms, Polianka.Config.get(:edge_link_retry_ms))
      |> Map.put_new(:blob_opts, store: st.store)

    {:ok, State |> struct(old) |> open_mirror()}
  end

  @impl true
  def handle_call({:register, edge, pid}, f, st), do: handle_call({:register, edge, pid, %{}}, f, st)
  def handle_call({:register, edge, pid, info}, f, st), do: call_register(edge, pid, info, f, st)
  def handle_call({:events, edge, items}, _f, st), do: call_events(edge, items, st)
  def handle_call({:command, edge, idem_key, cmd, ttl}, _f, st), do: call_command(edge, idem_key, cmd, ttl, st)
  def handle_call({:command_status, idem_key}, _f, st), do: {:reply, st.cmds[idem_key], st}
  def handle_call({:check, _edge, f}, _f, st), do: call_check(f, st)
  def handle_call({:policy, p}, _f, st), do: call_put_policy(p, st)
  def handle_call({:owner, sid}, _f, st), do: {:reply, owner_of(st, sid), st}
  def handle_call(:edges, _f, st), do: {:reply, st.status, st}
  def handle_call({:blob_source, sha}, _f, st), do: call_blob_source(sha, st)
  def handle_call({:blob_sources, sha}, _f, st), do: call_blob_sources(sha, st)
  def handle_call({:fetch_blob, edge, sha, t}, from, st), do: call_fetch_blob(edge, sha, t, from, st)

  defp call_register(edge, pid, info, from, st) do
    st = if st.policy == nil, do: load_policy(st), else: st
    # Never welcome with a guessed ack or policy: on a store error the socket closes 1011 and
    # the edge retries with backoff (review B2).
    with %{} <- st.policy || {:error, :policy_unavailable},
         {:ok, last, st} <- last_seq(st, edge),
         {:ok, st} <- ensure_loaded(st, edge) do
      case st.conns[edge] do
        {old, ref} when old != pid ->
          Process.demonitor(ref, [:flush])
          send(old, :superseded)

        _ ->
          :ok
      end

      ref = Process.monitor(pid)
      caps = hello_caps(info)
      info = if is_map(info), do: Map.take(info, ["host_id", "blob_dir"]), else: %{}
      st = Map.update(st, :edge_info, %{edge => info}, &Map.put(&1, edge, info))

      st =
        publish(%{
          st
          | conns: Map.put(st.conns, edge, {pid, ref}),
            status: Map.put(st.status, edge, %{up: true, since: now()})
        })

      # the grant snapshot is folded off the core process (a cold fold pages the whole log), which
      # answers the register itself; core keeps serving other edges meanwhile
      welcome = %{ack: last, policy: st.policy, cmds: pending_cmds(st, edge)}
      grants_async(from, welcome, edge, caps, st)
      {:noreply, st}
    else
      {:error, e} ->
        Logger.warning("edge #{edge}: register refused, store #{inspect(e)}")
        {:reply, {:error, {:store, e}}, st}
    end
  end

  defp call_events(edge, items, st) do
    {reply, st} = ingest(edge, items, st)
    {:reply, reply, st}
  end

  defp call_command(edge, idem_key, cmd, ttl, st) do
    case ensure_loaded(st, edge) do
      {:ok, st} -> create_command(st, edge, idem_key, new_cmd(edge, idem_key, cmd, ttl))
      {:error, e} -> {:reply, {:error, {:store, e}}, st}
    end
  end

  defp call_check(f, st) do
    st = if st.policy == nil, do: load_policy(st), else: st
    ok = get_in(st.policy || %{}, ["grants", f["class"]]) == true
    {:reply, %{"t" => "check_r", "ref" => f["ref"], "ok" => ok}, st}
  end

  defp call_put_policy(p, st) do
    case EventStore.meta_put(st.store, "edge_policy", JSON.encode!(p)) do
      :ok ->
        for {_, {pid, _}} <- st.conns, do: send(pid, {:edge_push, %{"t" => "policy", "policy" => p}})
        {:reply, :ok, %{st | policy: p}}

      e ->
        {:reply, {:error, {:store, e}}, st}
    end
  end

  defp call_blob_source(sha, st) do
    r =
      case EventStore.entity_get(st.store, "blob_src", sha) do
        %{"edge" => e} -> e
        _ -> nil
      end

    {:reply, r, st}
  rescue
    _ -> {:reply, nil, st}
  catch
    :exit, _ -> {:reply, nil, st}
  end

  defp call_blob_sources(sha, st) do
    {:reply, e, st} = call_blob_source(sha, st)
    {:reply, if(e, do: [e], else: st.conns |> Map.keys() |> Enum.sort()), st}
  end

  defp call_fetch_blob(edge, sha, t, from, st) do
    cond do
      not is_binary(sha) or not Regex.match?(~r/\A[0-9a-f]{64}\z/, sha) -> {:reply, {:error, :bad_hash}, st}
      b = st.blobs[sha] -> {:noreply, put_in(st.blobs[sha], %{b | waiters: [from | b.waiters]})}
      Polianka.Blobs.exists?(sha, st.blob_opts) -> {:reply, {:ok, sha}, st}
      true -> call_request_blob(edge, sha, t, from, st)
    end
  end

  defp call_request_blob(edge, sha, t, from, st) do
    case st.conns[edge] do
      nil ->
        {:reply, {:error, {:offline, edge}}, st}

      {pid, _} ->
        ref = Polianka.EdgeLink.Ulid.generate()
        timer = Process.send_after(self(), {:blob_timeout, sha, ref}, t)
        # same machine: read the edge's blob file (off the writer), else the blob_get frame
        case Polianka.Locality.blob_dir(Map.get(st, :edge_info, %{})[edge]) do
          nil -> send(pid, {:edge_push, %{"t" => "blob_get", "ref" => ref, "sha256" => sha}})
          dir -> blob_read_local(dir, edge, sha, ref, st.blob_opts)
        end

        {:noreply, put_in(st.blobs[sha], %{ref: ref, edge: edge, waiters: [from], timer: timer})}
    end
  end

  defp ingest(edge, items, st) do
    case last_seq(st, edge) do
      {:error, e} ->
        {{:error, {:store, e}}, st}

      {:ok, last, st} ->
        note_blobs(st, edge, items, last)
        {new_last, nacks} = apply_items(Enum.sort_by(items, & &1["seq"]), edge, last, st)

        st =
          if new_last != last do
            :ok = EventStore.meta_put(st.store, "edge_seq:" <> edge, Integer.to_string(new_last))
            %{st | seqs: Map.put(st.seqs, edge, new_last)}
          else
            st
          end

        {{:ok, new_last, nacks}, st}
    end
  rescue
    e in MatchError -> {{:error, Exception.message(e)}, st}
  end

  @impl true
  # The same batch for a connection's socket process, which must go on serving its other frames
  # (tool_req, tool_res pushes, pings) while the store commits: the ack is pushed when done.
  def handle_cast({:events, edge, items, reply_to}, st) do
    {reply, st} = ingest(edge, items, st)

    case reply do
      {:ok, a, nacks} -> send(reply_to, {:edge_push, %{"t" => "ack", "seq" => a, "nacks" => nacks}})
      _ -> :ok
    end

    {:noreply, st}
  end

  def handle_cast({:blob_reply, edge, %{"sha256" => sha, "ref" => ref} = f}, st) do
    case st.blobs[sha] do
      %{ref: ^ref, edge: ^edge} ->
        me = self()
        bopts = st.blob_opts
        # decode, verify and write off the single writer
        Polianka.Bg.start("blob #{sha} from #{edge}", fn ->
          r =
            with nil <- f["error"] && {:error, {:edge, f["error"]}},
                 {:ok, bytes} <- (is_binary(f["data"]) && Base.decode64(f["data"])) || {:error, :bad_frame},
                 true <- :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) == sha || {:error, :hash_mismatch} do
              Polianka.Blobs.put_hashed(sha, bytes, bopts)
            else
              :error -> {:error, :bad_frame}
              e -> e
            end

          send(me, {:blob_done, sha, ref, r})
        end)

        {:noreply, st}

      _ ->
        {:noreply, st}
    end
  end

  def handle_cast(_, st), do: {:noreply, st}

  @impl true
  def handle_info({:cmd_results, rs}, st), do: {:noreply, %{st | cmds: settle(rs, st.store, st.cmds)}}

  def handle_info({:DOWN, ref, :process, _, _}, st) do
    case Enum.find(st.conns, fn {_, {_, r}} -> r == ref end) do
      {edge, _} ->
        {:noreply,
         publish(%{
           st
           | conns: Map.delete(st.conns, edge),
             status: Map.put(st.status, edge, %{up: false, since: now()})
         })}

      nil ->
        {:noreply, st}
    end
  end

  def handle_info({:grants_folded, %GrantFold{} = c}, st),
    do: {:noreply, %{st | grant_cache: GrantFold.newer(st.grant_cache, c)}}

  def handle_info({:blob_done, sha, ref, r}, st), do: {:noreply, blob_finish(st, sha, ref, r)}

  # the local read missed (no file, unreadable, other content): ask the edge over the link
  def handle_info({:blob_fallback, sha, ref}, st), do: {:noreply, blob_fallback(st, sha, ref)}
  def handle_info({:blob_timeout, sha, ref}, st), do: {:noreply, blob_finish(st, sha, ref, {:error, :timeout})}

  # records path (lane C): want `grant` records for topics whose grant switch is not "old" (GrantFold.sync/2)
  def handle_info(:grant_sync, st) do
    GrantFold.sync_async(st.store, st.grant_cache)
    grant_sync_tick()
    {:noreply, st}
  end

  def handle_info(:load_policy, %{policy: nil} = st), do: {:noreply, load_policy(st)}
  def handle_info(_, st), do: {:noreply, st}

  defp settle(rs, store, cmds) do
    Enum.reduce(rs, cmds, fn p, acc ->
      id = p["cmd_id"]

      case acc do
        %{^id => %{"status" => "pending"} = c} ->
          done = CmdLog.done(c, p)
          dup = record_result(store, c, p) == {:ok, :duplicate}
          if not dup and Process.whereis(Polianka.PubSub), do: broadcast_result(id, done)
          Map.put(acc, id, done)

        _ ->
          acc
      end
    end)
  end

  # records path: the edge answer on the request (a command logged before the switch gets its request first);
  # a repeat of a final answer is `{:ok, :duplicate}` (issue 3), any error is logged and the old path goes on
  defp record_result(store, %{"edge" => edge} = c, p) when is_binary(edge) do
    if cmd_mode(store, edge) == "new",
      do: records(edge, :old, fn -> record_result_new(store, edge, c, p) end),
      else: :old
  end

  defp record_result(_, _, _), do: :old

  defp record_result_new(store, edge, %{"id" => id} = c, p) do
    case Fill.result(store, edge, id, p["status"], p["result"]) do
      {:ok, _} = ok ->
        ok

      {:error, _} ->
        with({:ok, _} <- submit_record(store, edge, c), do: Fill.result(store, edge, id, p["status"], p["result"]))
    end
    |> tap(fn
      {:ok, _} -> :ok
      e -> Logger.warning("cmd #{id} edge #{edge}: adhoc result not recorded (#{inspect(e)}), log only")
    end)
  end

  defp cmd_mode(store, edge), do: records(edge, "old", fn -> Fill.mode(store, edge) end)

  # records reads raise on a store error (`Polianka.Records.Store`): log it, the command log goes on alone
  defp records(edge, fallback, fun) do
    fun.()
  rescue
    e in RuntimeError ->
      Logger.warning("edge #{edge}: adhoc records failed (#{Exception.message(e)}), command log only")
      if is_function(fallback, 0), do: fallback.(), else: fallback
  end

  defp blob_fallback(st, sha, ref) do
    case st.blobs[sha] do
      %{ref: ^ref, edge: edge} ->
        case st.conns[edge] do
          {pid, _} ->
            send(pid, {:edge_push, %{"t" => "blob_get", "ref" => ref, "sha256" => sha}})
            st

          nil ->
            blob_finish(st, sha, ref, {:error, {:offline, edge}})
        end

      _ ->
        st
    end
  end

  # ---------------------------------------------------------------- internals

  defp blob_read_local(dir, edge, sha, ref, bopts) do
    me = self()

    Polianka.Bg.start("blob #{sha} local from #{edge}", fn ->
      msg =
        with {:ok, bytes} <- Polianka.EdgeStore.blob_get(dir, sha),
             true <- :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) == sha do
          {:blob_done, sha, ref, Polianka.Blobs.put_hashed(sha, bytes, bopts)}
        else
          _ -> {:blob_fallback, sha, ref}
        end

      send(me, msg)
    end)
  end

  defp blob_finish(st, sha, ref, r) do
    case st.blobs[sha] do
      %{ref: ^ref, waiters: w, timer: t} ->
        Process.cancel_timer(t)
        for from <- w, do: GenServer.reply(from, r)
        %{st | blobs: Map.delete(st.blobs, sha)}

      _ ->
        st
    end
  end

  # Remember which edge holds each blob its new events reference, so a later reader (blob
  # controller, report figures) knows whom to `fetch_blob/3` from. First reporter wins.
  defp note_blobs(st, edge, items, last) do
    for %{"seq" => n, "ev" => ev} when is_integer(n) and n > last <- items,
        sha <- blob_refs(ev, []) |> Enum.uniq(),
        EventStore.entity_get(st.store, "blob_src", sha) == nil,
        do: EventStore.entity_put(st.store, "blob_src", sha, "edge:" <> edge, %{"edge" => edge, "at" => now()})

    :ok
  rescue
    e -> Logger.warning("edge #{edge}: blob refs not recorded: #{Exception.message(e)}")
  end

  defp blob_refs(%{"sha256" => sha, "size" => n} = m, acc) when is_binary(sha) and is_integer(n),
    do: blob_refs(Map.drop(m, ["sha256"]), [sha | acc])

  # attachments (report figures, post files) reference their upload as `"blob" => "sha256:<hex>"`
  defp blob_refs(%{"blob" => "sha256:" <> sha} = m, acc) when byte_size(sha) == 64,
    do: blob_refs(Map.delete(m, "blob"), [sha | acc])

  defp blob_refs(m, acc) when is_map(m), do: Enum.reduce(Map.values(m), acc, &blob_refs/2)
  defp blob_refs(l, acc) when is_list(l), do: Enum.reduce(l, acc, &blob_refs/2)
  defp blob_refs(_, acc), do: acc

  # Plan the batch (dedupe, gap stop, ownership), then append each contiguous same-topic run of
  # events in one store call (review S5): one group commit per run instead of per event.
  defp apply_items(items, edge, last, st) do
    for %{"ev" => %{} = ev} <- items, do: Polianka.Latency.mark(:core_recv, ev)
    ops = plan(items, edge, last, [], st)
    run_ops(ops, edge, last, [], st)
  end

  defp plan([], _edge, _pos, ops, _st), do: Enum.reverse(ops)

  defp plan([%{"seq" => n} | rest], edge, pos, ops, st) when is_integer(n) and n <= pos,
    do: plan(rest, edge, pos, ops, st)

  defp plan([%{"seq" => n, "sid" => sid, "topic" => topic, "ev" => ev} | rest], edge, pos, ops, st)
       when n == pos + 1 and is_binary(sid) and is_binary(topic) and is_map(ev) do
    owner = owner_of(st, sid)

    cond do
      owner == nil and set_owner(st, sid, edge) != :ok ->
        Enum.reverse(ops)

      owner not in [nil, edge] ->
        plan(rest, edge, n, [{:nack, n, "not_owner"} | ops], st)

      true ->
        ev = Map.put_new(ev, "node", edge)
        ev = if is_map(ev["payload"]), do: update_in(ev["payload"], &Map.put_new(&1, "sid", sid)), else: ev
        plan(rest, edge, n, [{:append, n, topic, ev} | ops], st)
    end
  end

  defp plan([%{"seq" => n} | rest], edge, pos, ops, st) when n == pos + 1,
    do: plan(rest, edge, n, [{:nack, n, "bad_frame"} | ops], st)

  # gap or malformed seq: stop, the edge resends from the ack
  defp plan(_, _edge, _pos, ops, _st), do: Enum.reverse(ops)

  defp run_ops([], _edge, last, nacks, _st), do: {last, Enum.reverse(nacks)}

  defp run_ops([{:nack, n, reason} | rest], edge, _last, nacks, st),
    do: run_ops(rest, edge, n, [%{"seq" => n, "reason" => reason} | nacks], st)

  defp run_ops([{:append, _, topic, _} | _] = ops, edge, last, nacks, st) do
    {run, rest} = Enum.split_while(ops, &match?({:append, _, ^topic, _}, &1))

    case append_run(st, topic, run) do
      {:ok, run_nacks} ->
        {:append, n, _, _} = List.last(run)
        run_ops(rest, edge, n, Enum.reverse(run_nacks, nacks), st)

      {:error, n_ok, run_nacks, e} ->
        Logger.warning("edge #{edge} after seq #{n_ok || last}: store #{inspect(e)}, holding")
        {n_ok || last, Enum.reverse(Enum.reverse(run_nacks, nacks))}
    end
  end

  defp append_run(st, topic, run) do
    evs = Enum.map(run, &elem(&1, 3))

    case EventStore.append(st.store, topic, evs) do
      {:ok, _} ->
        Polianka.Latency.mark(:commit, evs)
        project(st, topic, evs)
        note_results(topic, evs)
        {:ok, []}

      # one bad event fails the whole call: retry the run one by one to nack just that one
      {:error, :bad_event} when length(run) > 1 ->
        append_each(st, topic, run, nil, [])

      {:error, :bad_event} ->
        {:ok, [%{"seq" => elem(hd(run), 1), "reason" => "bad_event"}]}

      {:error, e} ->
        {:error, nil, [], e}
    end
  end

  # Elixir-hosted sessions: durable jcode events -> transcript entries (best effort: the events
  # are stored, a failed projection must not hold the link)
  defp project(st, topic, evs) do
    Polianka.EdgeLink.Native.project(EventStore, st.store, topic, evs)
  rescue
    e -> Logger.warning("transcript projection for #{topic} failed: #{Exception.message(e)}")
  catch
    :exit, e -> Logger.warning("transcript projection for #{topic} failed: #{inspect(e)}")
  end

  defp append_each(_st, _topic, [], _n_ok, nacks), do: {:ok, Enum.reverse(nacks)}

  defp append_each(st, topic, [{:append, n, _, ev} | rest], n_ok, nacks) do
    case EventStore.append(st.store, topic, [ev]) do
      {:ok, _} ->
        project(st, topic, [ev])
        note_results(topic, [ev])
        append_each(st, topic, rest, n, nacks)

      {:error, :bad_event} ->
        append_each(st, topic, rest, n, [%{"seq" => n, "reason" => "bad_event"} | nacks])

      {:error, e} ->
        {:error, n_ok, Enum.reverse(nacks), e}
    end
  end

  # Only a successful read is cached (review B2): a failure (timeout while the store is
  # :starting, store down) must never become a cached 0 that wedges the link on a gap.
  defp last_seq(st, edge) do
    case st.seqs do
      %{^edge => n} ->
        {:ok, n, st}

      _ ->
        case EventStore.meta_get(st.store, "edge_seq:" <> edge) do
          {:ok, v} when is_binary(v) ->
            n = String.to_integer(v)
            {:ok, n, %{st | seqs: Map.put(st.seqs, edge, n)}}

          {:ok, nil} ->
            {:ok, 0, %{st | seqs: Map.put(st.seqs, edge, 0)}}

          {:error, e} ->
            {:error, e}

          other ->
            {:error, other}
        end
    end
  end

  defp load_policy(st) do
    case EventStore.meta_get(st.store, "edge_policy", 5_000) do
      {:ok, v} when is_binary(v) ->
        %{st | policy: JSON.decode!(v), retry_ms: Polianka.Config.get(:edge_link_retry_ms)}

      {:ok, nil} ->
        %{st | policy: %{}, retry_ms: Polianka.Config.get(:edge_link_retry_ms)}

      e ->
        Logger.warning("edge link: policy unavailable (#{inspect(e)}), retrying in #{st.retry_ms} ms")
        Process.send_after(self(), :load_policy, st.retry_ms)
        %{st | retry_ms: min(st.retry_ms * 2, Polianka.Config.get(:edge_link_retry_max_ms))}
    end
  end

  # The standing grants as core knows them (the fold of its `grant.changed` events, the same rows the core
  # `grants` table projects), sent in the welcome so a restored or fresh edge rebuilds `broker_grants.json`
  # (`Polianka.Broker.Grants.restore/2`), limited to the topics that edge serves (`GrantFold.rows/2`). The
  # fold is incremental (`GrantFold.advance/2` reads only events past the cached rowid) and runs in a task
  # that replies to the register; a read failure sends no list, never an empty one.
  defp grants_async(from, welcome, edge, caps, st),
    do: GrantFold.reply_async(from, welcome, edge, st.store, st.grant_cache, caps)

  # the edge's hello caps (a list of strings), else nil: an edge without caps keeps every grant in its welcome
  defp hello_caps(%{"caps" => caps}) when is_list(caps), do: if(Enum.all?(caps, &is_binary/1), do: caps)
  defp hello_caps(_), do: nil

  defp warm_grants(st), do: GrantFold.warm(st.store)
  defp grant_sync_tick, do: Process.send_after(self(), :grant_sync, 5_000)

  defp owner_of(st, sid), do: owner_in(st.store, sid)

  defp owner_in(store, sid) do
    case EventStore.entity_get(store, "session_owner", sid) do
      %{"edge" => e} -> e
      nil -> nil
      err -> raise MatchError, term: err
    end
  end

  defp set_owner(st, sid, edge),
    do: EventStore.entity_put(st.store, "session_owner", sid, "edge:" <> edge, %{"edge" => edge, "at" => now()}) |> ok()

  defp ok({:ok, _}), do: :ok
  defp ok(o), do: o

  defp pending_cmds(st, edge) do
    case for({_, %{"edge" => ^edge, "status" => "pending"} = c} <- st.cmds, do: c) do
      [] -> []
      l -> [CmdLog.frame(Enum.sort_by(l, & &1["created_ms"]))]
    end
  end

  # the open commands of an edge come from its command topic, once per core run
  defp ensure_loaded(st, edge) do
    if edge in st.cmd_loaded do
      {:ok, st}
    else
      with {:ok, m} <- load_cmds(st.store, edge),
           do: {:ok, %{st | cmds: Map.merge(m, st.cmds), cmd_loaded: [edge | st.cmd_loaded]}}
    end
  end

  # by the `adhoc` switch on `_cmd:<edge>`: "old" the log; "shadow" the log, compared with the records;
  # "new" fill the records from the log once, then the log with final records applied; rollback the same
  defp load_cmds(store, edge),
    do: records(edge, fn -> CmdLog.load(store, edge) end, fn -> load_cmds_by_mode(store, edge) end)

  defp load_cmds_by_mode(store, edge) do
    case {Switch.rollback?(), Switch.stored_mode(store, Fill.kind(), Fill.topic(edge))} do
      {_, "old"} -> CmdLog.load(store, edge)
      {true, _} -> Fill.old_queue(store, store, edge)
      {false, "shadow"} -> Fill.shadow(store, store, edge)
      {false, "new"} -> fill_and_load(store, edge)
    end
  end

  defp fill_and_load(store, edge) do
    case Fill.fill(store, store, edge) do
      {:ok, %{errors: []}} -> :ok
      r -> Logger.warning("edge #{edge}: adhoc fill incomplete (#{inspect(r)}), those commands stay log only")
    end

    Fill.old_queue(store, store, edge)
  end

  # results the edge appended to its command topic: close the open command and tell the waiters
  defp note_results(topic, evs) do
    if String.starts_with?(topic, "_cmd:") do
      rs = for %{"type" => "command.result", "payload" => %{"cmd_id" => _}} = e <- evs, do: e["payload"]
      if rs != [], do: send(self(), {:cmd_results, rs})
    end

    :ok
  end

  defp now, do: System.os_time(:millisecond)
end
