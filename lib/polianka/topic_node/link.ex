defmodule Polianka.TopicNode.Link do
  @moduledoc """
  The topic node's link to the hub (`Polianka.TopicLink.Proto` over a `Link.Transport`).

  The node owns the topic's events and the hub keeps a replica. The Link keeps it fed:

    * on connect it says `hello` (proto, mode, topic, home, epochs, `schema_version`, `head_seq`, `acked_seq`,
      release) and waits for `welcome`; `nack` `proto` stops it for good ("update: rerun pjcode"),
      `nack` `not_home` / `stale_owner` parks it until `unpark/1`
    * after `welcome` it replays the queued frames of `TopicNode.Outbox` (`topic_register` first), then streams the
      events past `hub_acked_seq` in pages (`@page`), at most `@window` pages unacknowledged; `ack` `upto_seq`
      moves `hub_acked_seq` (a `meta` row of `topic.db`, so a restart resumes where the hub is). A hub that was
      restored from a backup acks lower and the node sends the gap again; an `ack` with `gap` (a frame skipped past the
      hub's replica) rewinds the stream to its `upto_seq`.
    * `cmds` from the hub run on the node: each is recorded as `command.created`, applied with `apply_fun`
      in a task, recorded as `command.result` and answered with `cmd_result`. A command id seen twice is answered
      from the outbox memo and never applied twice; an expired command is answered `expired` unapplied.
    * `append` from the hub (capability `append` in `hello`): the hub never numbers an event of this topic, it sends
      the events here, the node appends them (idempotent by id) and answers `appended` with the seqs.
    * a `welcome` while linked is a resync: the hub repaired its copy and the node resumes from its `acked_seq`;
      `nack` `unsupported` (the hub could not take the events) parks the link and tries again after `unpark_ms`.
    * `status` goes out when it changed, at most once a second.
    * a lost connection is retried with a backoff of 1 s doubling to 30 s.

  In smoke mode (the migration window's check) it says `hello` and nothing else: it queues nothing, writes
  nothing and applies no command (failure-audit W2/W3). The Link owns no ask timers: asks time out on the node's
  clock in the root's sweep whether or not the hub is reachable (W7).

  Options: `topic` and `home` (required), `store` (default `Topic.Store.name(topic)`), `transport` (default
  `Transport.Ws`) with `transport_opts`, `mode` (`:normal` | `:smoke`), `release`, `window_epoch`,
  `position_fun/0` (head and acked seq, for a smoke node without a store), `status_fun/0`, `apply_fun/1`,
  `append_fun/1` (default `Topic.append/2`), `page`, `pump_ms`, `backoff` (`{min_ms, max_ms}`), `cmd_ms`, `name`.
  """
  use GenServer
  require Logger

  alias Polianka.Blobs
  alias Polianka.Events.LiveOut
  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.Topic
  alias Polianka.TopicLink.{CopyCheck, Proto}
  alias Polianka.TopicNode.Link.Transport.Ws
  alias Polianka.TopicNode.Outbox

  @page 250
  @window 4
  @pump_ms 500
  @status_ms 1_000
  @cmd_ms 60_000
  @backoff {1_000, 30_000}
  @call_ms 5_000
  @unpark_ms 30_000
  @live_max 65_536
  # the hub's /ws/topic takes frames up to 256 MiB: base64 of this fits in one
  @blob_max 11 * 1_048_576

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Connection phase and positions (`:down | :hello | :synced | :parked | :stopped`)."
  def state(server \\ __MODULE__), do: GenServer.call(server, :state, @call_ms)

  @doc """
  Ask the hub `q` with `args` over the link (lane G: `records_since`, `records_see`, see
  `Polianka.TopicLink.RecordsLink`): `{:ok, map}` or `{:error, reason}` (`:down` when not synced, `:timeout`).
  """
  def ask(server \\ __MODULE__, q, args, timeout \\ 30_000) when is_binary(q) and is_map(args) do
    GenServer.call(server, {:ask, q, args, timeout}, timeout + @call_ms)
  end

  @doc """
  Send a `_hub_run` / `_hub_run_status` ToolReqFrame to core over this link (a `hub_run` / `hub_run_status` ask,
  answered by `Polianka.EdgeLink.HubRun.topic_res/3`): `{:ok, tool_res_frame}`; `{:error, :not_sent}` when the
  link is not synced (or not running), so core provably never got it; `{:error, :lost}` when the link dropped
  after the send (core may run it: ask `_hub_run_status`); `{:error, :timeout}`. A hub that does not answer asks,
  or does not know the question, gives a refusal frame (`"ok" => false`).
  """
  def tool_req(server \\ __MODULE__, %{"req_id" => id} = frame, timeout) do
    q = if frame["tool"] == "_hub_run_status", do: "hub_run_status", else: "hub_run"

    with %{phase: :synced} <- phase(server),
         {:ok, %{} = res} <- ask(server, q, frame, timeout) do
      {:ok, res}
    else
      :not_running -> {:error, :not_sent}
      %{phase: _} -> {:error, :not_sent}
      :no_cap -> {:ok, refusal(id, "this hub does not answer questions over the topic link")}
      {:error, :down} -> {:error, :lost}
      {:error, :timeout} -> {:error, :timeout}
      {:error, text} when is_binary(text) -> {:ok, refusal(id, "core cannot run #{frame["tool"]} for a topic: #{text}")}
      other -> {:error, other}
    end
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp phase(server) do
    state(server)
  catch
    :exit, _ -> :not_running
  end

  defp refusal(id, text), do: %{"t" => "tool_res", "req_id" => id, "ok" => false, "is_error" => true, "text" => text}

  @doc "Leave `:parked` and connect again."
  def unpark(server \\ __MODULE__), do: GenServer.cast(server, :unpark)

  @doc """
  Keep `bytes` in the topic's own blob store and queue them for the hub (`blob_put`). The caller does the hashing
  and the file write; the Link only queues the id. `{:ok, sha256}` or the store's error.
  """
  def put_blob(server \\ __MODULE__, bytes, opts \\ []) when is_binary(bytes) do
    store = GenServer.call(server, :store, @call_ms)

    with {:ok, sha} <- Blobs.put(bytes, store: store, origin: "topic_node", mime: opts[:mime]) do
      GenServer.cast(server, {:blob_put, sha, opts[:mime]})
      {:ok, sha}
    end
  end

  @impl true
  def init(opts) do
    topic = Keyword.fetch!(opts, :topic)

    st = %{
      o: opts,
      topic: topic,
      store: opts[:store] || Topic.Store.name(topic),
      mode: opts[:mode] || :normal,
      transport: opts[:transport] || Ws,
      conn: nil,
      phase: :down,
      backoff: elem(opts[:backoff] || @backoff, 0),
      acked: nil,
      sent: 0,
      pump_ref: nil,
      status: nil,
      status_at: nil,
      cmds: MapSet.new(),
      nack: nil,
      epoch: System.os_time(:second),
      live: false,
      ask: false
    }

    LiveOut.register()
    {:ok, st, {:continue, :boot}}
  end

  @impl true
  def handle_continue(:boot, st) do
    if st.mode == :normal, do: Outbox.push(st.store, Proto.topic_register(st.topic, st.o[:home]))
    send(self(), :connect)
    {:noreply, st}
  end

  @impl true
  def handle_call(:store, _from, st), do: {:reply, st.store, st}

  # a hub that did not welcome with `"ask"` does not answer questions (older hubs close on unknown frames)
  def handle_call({:ask, _q, _args, _timeout}, _from, %{phase: :synced, mode: :normal, ask: false} = st),
    do: {:reply, :no_cap, st}

  def handle_call({:ask, q, args, timeout}, from, %{phase: :synced, mode: :normal, ask: true} = st) do
    id = "nask_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    case send_frame(st, Proto.ask(id, q, args)) do
      :ok ->
        Process.send_after(self(), {:ask_timeout, id}, timeout)
        {:noreply, Map.put(st, :asks, Map.put(Map.get(st, :asks, %{}), id, from))}

      _ ->
        {:reply, {:error, :down}, st}
    end
  end

  def handle_call({:ask, _q, _args, _timeout}, _from, st), do: {:reply, {:error, :down}, st}

  def handle_call(:state, _from, st),
    do: {:reply, %{phase: st.phase, acked: st.acked, sent: st.sent, conn: st.conn, nack: st.nack}, st}

  @impl true
  def handle_cast(:unpark, %{phase: :parked} = st), do: {:noreply, connect(%{st | phase: :down})}
  def handle_cast(:unpark, st), do: {:noreply, st}

  def handle_cast({:blob_put, sha, mime}, %{mode: :normal} = st) do
    frame = if mime, do: Map.put(Proto.blob_put(sha), "mime", mime), else: Proto.blob_put(sha)
    if Outbox.push(st.store, frame) and st.phase == :synced, do: send_queued(st, frame)
    {:noreply, st}
  end

  def handle_cast({:blob_put, _sha, _mime}, st), do: {:noreply, st}

  @impl true
  def handle_info(:connect, %{phase: :down, conn: nil} = st), do: {:noreply, connect(st)}
  def handle_info(:pump, st), do: {:noreply, st |> pump() |> schedule_pump()}

  def handle_info({:link_frame, conn, text}, %{conn: conn} = st) do
    case Proto.decode(text) do
      {:ok, frame} ->
        {:noreply, frame(frame, st)}

      {:error, reason} ->
        Logger.warning("topic link #{st.topic}: dropped a bad frame: #{inspect(reason)}")
        {:noreply, st}
    end
  end

  def handle_info({:link_closed, conn, reason}, %{conn: conn} = st) do
    Logger.info("topic link #{st.topic}: connection closed: #{inspect(reason)}")
    {:noreply, disconnect(st)}
  end

  # a live event of a session (never stored): sent when the hub said it takes them, dropped otherwise
  def handle_info({:live, sid, ev}, %{phase: :synced} = st) do
    if Map.get(st, :live, false), do: send_live(st, sid, ev)
    {:noreply, st}
  end

  def handle_info({:append_done, id, result}, st) do
    send_frame(st, Proto.appended(id, result))
    {:noreply, st}
  end

  def handle_info({:answer_done, frame}, st) do
    send_frame(st, frame)
    {:noreply, st}
  end

  def handle_info({:ask_timeout, id}, st), do: {:noreply, reply_ask(st, id, {:error, :timeout})}

  def handle_info(:unpark_try, %{phase: :parked} = st), do: {:noreply, connect(%{st | phase: :down})}
  def handle_info(:unpark_try, st), do: {:noreply, st}

  def handle_info({:cmd_done, id, status, result}, st), do: {:noreply, finish_cmd(st, id, status, result)}
  def handle_info({:cmd_timeout, id}, st), do: {:noreply, finish_cmd(st, id, "failed", "timed out")}
  def handle_info(_, st), do: {:noreply, st}

  # ---- connection ----

  defp connect(st) do
    case st.transport.connect(st.o[:transport_opts] || [], self()) do
      {:ok, conn} ->
        st = %{st | conn: conn, phase: :hello}
        send_frame(st, Proto.hello(hello_args(st)))
        st

      {:error, reason} ->
        Logger.debug("topic link #{st.topic}: connect failed: #{inspect(reason)}")
        retry(st)
    end
  end

  defp disconnect(%{conn: nil} = st), do: st

  defp disconnect(st) do
    st.transport.close(st.conn)
    retry(%{fail_asks(st) | conn: nil, phase: :down})
  end

  # questions sent on a closed conn get no answer: their callers hear :down now, not at their timeout
  defp fail_asks(st) do
    for {_id, from} <- Map.get(st, :asks, %{}), do: GenServer.reply(from, {:error, :down})
    Map.put(st, :asks, %{})
  end

  defp retry(st) do
    {_, max} = st.o[:backoff] || @backoff
    Process.send_after(self(), :connect, st.backoff)
    %{st | backoff: min(st.backoff * 2, max)}
  end

  defp stop_link(st, phase) do
    if st.conn, do: st.transport.close(st.conn)
    %{fail_asks(st) | conn: nil, phase: phase}
  end

  defp send_frame(%{conn: nil}, _), do: {:error, :down}
  defp send_frame(st, frame), do: st.transport.send_frame(st.conn, Proto.encode(frame))

  defp hello_args(st) do
    pos = position(st)

    %{
      mode: st.mode,
      topic: st.topic,
      home: st.o[:home],
      node_epoch: st.epoch,
      window_epoch: st.o[:window_epoch] || 0,
      schema_version: Topic.Store.schema_version(),
      head_seq: pos.head_seq,
      acked_seq: pos.acked_seq,
      release: st.o[:release],
      token: st.o[:token],
      # records (lane D1): the hub routes messages as records only to a node that says it reads them (c13 rule 5)
      # lane G: "ask" carries records_pull / records_push
      caps: ["append", "ask", "records/1", Polianka.Records.Switch.kind_cap("message")]
    }
  end

  defp position(st) do
    case st.o[:position_fun] do
      f when is_function(f, 0) -> f.()
      _ -> %{head_seq: head_seq(st), acked_seq: acked_seq(st)}
    end
  end

  defp head_seq(st) do
    case Reader.last_seq(st.store, st.topic) do
      n when is_integer(n) -> n
      _ -> 0
    end
  end

  defp acked_seq(st) do
    case EventStore.meta_get(st.store, "hub_acked_seq") do
      {:ok, v} when is_binary(v) -> String.to_integer(v)
      {:ok, v} when is_integer(v) -> v
      _ -> 0
    end
  end

  # ---- frames from the hub ----

  defp frame(%{"t" => "welcome"} = f, st) do
    if Proto.supported?(f["proto"]) do
      welcomed(st, f)
    else
      Logger.warning("topic link #{st.topic}: hub speaks proto #{inspect(f["proto"])}: update: rerun pjcode")
      stop_link(st, :stopped)
    end
  end

  defp frame(%{"t" => "nack", "reason" => "proto"} = f, st) do
    Logger.warning("topic link #{st.topic}: #{f["text"] || "update: rerun pjcode"}")
    stop_link(st, :stopped)
  end

  defp frame(%{"t" => "nack", "reason" => reason} = f, st) do
    Logger.warning("topic link #{st.topic}: parked, hub nack #{reason}: #{f["text"]}")
    st = stop_link(st, :parked)
    # a refusal that is the hub's trouble (not "you are not the owner") is tried again: the hub may have healed
    if reason == "unsupported", do: Process.send_after(self(), :unpark_try, st.o[:unpark_ms] || @unpark_ms)
    %{st | nack: %{"reason" => reason, "text" => f["text"], "at" => System.os_time(:millisecond)}}
  end

  # the hub writes into this topic through the node: the node numbers the events, the hub's copy follows
  defp frame(%{"t" => "append", "id" => id, "events" => evs}, %{mode: :normal} = st) when is_list(evs) do
    me = self()
    fun = st.o[:append_fun] || (&Topic.append(st.topic, &1))

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      send(me, {:append_done, id, append_result(fun, evs)})
    end)

    st
  end

  # lane G: the hub asks about this topic's store (copy check, `Polianka.TopicLink.CopyCheck.answer/4`); the
  # answer is read in a task, the Link only sends it
  defp frame(%{"t" => "ask", "id" => id, "q" => q} = f, %{mode: :normal} = st) when is_binary(id) do
    me = self()
    store = st.store
    topic = st.topic
    args = f["args"] || %{}

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      send(me, {:answer_done, Proto.answer(id, CopyCheck.answer(store, topic, q, args))})
    end)

    st
  end

  defp frame(%{"t" => "answer", "id" => id} = f, st), do: reply_ask(st, id, Proto.answer_result(f))

  defp frame(%{"t" => "ack"} = f, st), do: acked(st, f)
  defp frame(%{"t" => "cmds", "cmds" => cmds}, %{mode: :normal} = st), do: Enum.reduce(cmds, st, &command/2)
  defp frame(_ignored, st), do: st

  defp reply_ask(st, id, result) do
    {from, asks} = Map.pop(Map.get(st, :asks, %{}), id)
    if from, do: GenServer.reply(from, result)
    Map.put(st, :asks, asks)
  end

  defp send_live(st, sid, ev) do
    text = Proto.encode(Proto.live(sid, ev))
    if byte_size(text) <= @live_max, do: st.transport.send_frame(st.conn, text)
  rescue
    e -> Logger.debug("topic link #{st.topic}: live event not sent: #{Exception.message(e)}")
  end

  defp welcomed(st, f) do
    st =
      Map.merge(st, %{live: f["live"] == true and st.mode == :normal, blobs: f["blobs"] == true, ask: f["ask"] == true})

    do_welcomed(st, f)
  end

  # a queued blob goes out with its bytes, and only to a hub that takes blobs (it stays queued for a newer one)
  defp send_queued(st, %{"t" => "blob_put", "sha256" => sha, "id" => id} = frame) do
    with true <- Map.get(st, :blobs, false),
         {:ok, bytes} <- Blobs.get(sha, store: st.store),
         true <- byte_size(bytes) <= @blob_max || {:too_big, byte_size(bytes)} do
      send_frame(st, Map.put(frame, "data", Base.encode64(bytes)))
    else
      false ->
        :ok

      other ->
        Logger.warning("topic link #{st.topic}: blob #{sha} not sent to the hub: #{inspect(other)}")
        Outbox.ack(st.store, [id])
    end
  end

  defp send_queued(st, frame), do: send_frame(st, frame)

  defp do_welcomed(%{mode: :smoke} = st, _f), do: %{st | phase: :synced, backoff: elem(st.o[:backoff] || @backoff, 0)}

  defp do_welcomed(%{phase: :synced} = st, %{"resync" => true} = f) do
    Logger.warning("topic link #{st.topic}: the hub repaired its copy, resuming from seq #{inspect(f["acked_seq"])}")
    welcomed(%{st | phase: :hello}, f)
  end

  defp do_welcomed(st, f) do
    # the hub's own count wins: a hub restored from a backup asks for the gap again
    acked = if is_integer(f["acked_seq"]), do: f["acked_seq"], else: acked_seq(st)
    if acked != acked_seq(st), do: EventStore.meta_put(st.store, "hub_acked_seq", Integer.to_string(acked))
    st = %{st | phase: :synced, acked: acked, sent: acked, backoff: elem(st.o[:backoff] || @backoff, 0)}
    for frame <- Outbox.pending(st.store), do: send_queued(st, frame)
    st |> pump() |> schedule_pump()
  end

  defp acked(st, f) do
    Outbox.ack(st.store, List.wrap(f["ids"]))
    upto = f["upto_seq"]
    gap? = f["gap"] == true

    cond do
      not is_integer(upto) ->
        st

      upto > (st.acked || 0) ->
        EventStore.meta_put(st.store, "hub_acked_seq", Integer.to_string(upto))
        pump(%{st | acked: upto, sent: if(gap?, do: upto, else: max(st.sent, upto))})

      # the hub holds `upto` and could not take what came after: send again from there (without this the window
      # stays full of frames the hub dropped and the replica stalls until the link drops)
      gap? and upto == st.acked and upto < st.sent ->
        pump(%{st | sent: upto})

      # the hub's position is below what the node had acked (a false ack from before the hub lost a write): move the
      # ack back to the hub's position and send from there, or the window stays full and the stream stalls
      gap? and upto < (st.acked || 0) ->
        EventStore.meta_put(st.store, "hub_acked_seq", Integer.to_string(upto))
        pump(%{st | acked: upto, sent: upto})

      true ->
        st
    end
  end

  # ---- events and status to the hub ----

  defp pump(%{phase: :synced, mode: :normal} = st), do: st |> stream_events() |> send_status()
  defp pump(st), do: st

  # one timer at a time, whatever called pump/1
  defp schedule_pump(%{phase: :synced, mode: :normal} = st) do
    if st.pump_ref, do: Process.cancel_timer(st.pump_ref)
    %{st | pump_ref: Process.send_after(self(), :pump, st.o[:pump_ms] || @pump_ms)}
  end

  defp schedule_pump(st), do: st

  defp stream_events(st) do
    page = st.o[:page] || @page

    if st.sent - st.acked >= @window * page do
      st
    else
      case EventStore.read(st.store, st.topic, st.sent, page) do
        {:ok, [first | _] = evs} ->
          send_frame(st, Proto.events(st.topic, first["seq"], evs))
          stream_events(%{st | sent: List.last(evs)["seq"]})

        _ ->
          st
      end
    end
  end

  defp send_status(st) do
    now = System.monotonic_time(:millisecond)
    s = with_head(st, (st.o[:status_fun] && st.o[:status_fun].()) || nil)

    if is_map(s) and s != st.status and (st.status_at == nil or now - st.status_at >= @status_ms) do
      send_frame(st, Proto.status(st.topic, s))
      %{st | status: s, status_at: now}
    else
      st
    end
  end

  defp with_head(st, %{} = s), do: Map.put(s, "head_seq", position(st).head_seq)
  defp with_head(_, s), do: s

  # ---- commands from the hub ----

  defp command(%{"id" => id} = c, st) do
    cond do
      f = Outbox.done(st.store, id) ->
        send_frame(st, f)
        st

      MapSet.member?(st.cmds, id) ->
        st

      expired?(c) ->
        record(st, c)
        finish_cmd(%{st | cmds: MapSet.put(st.cmds, id)}, id, "expired", "expired before it reached the node")

      true ->
        record(st, c)
        run_cmd(st, c)
    end
  end

  defp command(_, st), do: st

  defp expired?(%{"expires_at" => at}) when is_integer(at), do: at < System.os_time(:millisecond)
  defp expired?(_), do: false

  defp run_cmd(st, %{"id" => id} = c) do
    me = self()
    apply_fun = st.o[:apply_fun] || fn _ -> {:error, "this node applies no commands"} end

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      {status, result} = run(apply_fun, with_cmd_id(c["cmd"], id))
      send(me, {:cmd_done, id, status, result})
    end)

    Process.send_after(self(), {:cmd_timeout, id}, st.o[:cmd_ms] || @cmd_ms)
    %{st | cmds: MapSet.put(st.cmds, id)}
  end

  @doc """
  The hub command id threaded into a command the records gate writes as a record (`spawn`, `handoff` requests,
  the lifecycle commands' `session_run` want), so a resent command is the same record (one identity end to end). A `cmd_id` the command already has wins; other
  ops are passed unchanged.
  """
  def with_cmd_id(cmd, id) when is_map(cmd) do
    if Polianka.Records.Requests.Gate.gated?(cmd), do: Map.put_new(cmd, "cmd_id", id), else: cmd
  end

  def with_cmd_id(cmd, _id), do: cmd

  defp run(fun, cmd) do
    case fun.(cmd) do
      {:error, why} -> {"failed", json_safe(why)}
      {:ok, r} -> {"delivered", json_safe(r)}
      r -> {"delivered", json_safe(r)}
    end
  rescue
    e -> {"failed", Exception.message(e)}
  catch
    kind, reason -> {"failed", "#{kind}: #{inspect(reason)}"}
  end

  defp finish_cmd(st, id, status, result) do
    if MapSet.member?(st.cmds, id) do
      append(st, [
        %{
          "id" => "cmdres-" <> id,
          "type" => "command.result",
          "node" => st.o[:home],
          "payload" => %{"cmd_id" => id, "status" => status, "result" => result}
        }
      ])

      frame = Proto.cmd_result(id, status, result)
      Outbox.push(st.store, frame)
      Outbox.mark_done(st.store, id, frame)
      if st.phase == :synced, do: send_frame(st, frame)
      %{st | cmds: MapSet.delete(st.cmds, id)}
    else
      st
    end
  end

  defp record(st, %{"id" => id} = c) do
    rec = %{
      "edge" => st.o[:home],
      "id" => id,
      "cmd" => c["cmd"],
      "created_ms" => c["created_ms"] || System.os_time(:millisecond),
      "expires_at" => c["expires_at"],
      "status" => "pending"
    }

    # the hub's command log keeps the same command as `cmd-<id>` in `_cmd:t:<topic>`, and event ids are unique in the
    # core store: this copy needs its own id, or the replica refuses it and stalls (topic t_01M7XDFDD2 on 12-08)
    append(st, [%{"id" => "node-cmd-" <> id, "type" => "command.created", "node" => st.o[:home], "payload" => rec}])
  end

  defp append(st, events) do
    fun = st.o[:append_fun] || (&Topic.append(st.topic, &1))

    case fun.(events) do
      {:ok, _} ->
        :ok

      other ->
        Logger.warning("topic link #{st.topic}: could not record #{length(events)} command event(s): #{inspect(other)}")
    end
  end

  defp append_result(fun, evs) do
    case fun.(evs) do
      {:ok, seqs} when is_list(seqs) -> %{"seqs" => Enum.map(seqs, &if(is_integer(&1), do: &1, else: nil))}
      other -> %{"error" => inspect(other, limit: 5)}
    end
  rescue
    e -> %{"error" => Exception.message(e)}
  catch
    kind, reason -> %{"error" => "#{kind}: #{inspect(reason, limit: 5)}"}
  end

  defp json_safe(v) do
    JSON.encode!(v)
    v
  rescue
    e ->
      Logger.debug("topic link: result is not JSON (#{Exception.message(e)}), sending inspect")
      inspect(v)
  end
end
