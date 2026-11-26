defmodule Polianka.EdgeLink.Client do
  @moduledoc """
  Edge side of the link (spec §9): one websocket to core's `/ws/edge`, a durable outbox in
  edge.db (`Polianka.EdgeStore`), the persisted policy snapshot, and Lili's commands.

  * `publish/4` assigns the edge ULID in the caller. Text deltas are cast (never wait); any
    other event is a call that returns `{:ok, id}` only once the row is durably in edge.db. If
    edge.db fails (IO error, disk full) the event is kept in memory in order, retried every
    heartbeat, a banner is raised and the caller gets `{:error, {:store, reason}}`; the client
    never crashes on a store error.
  * Text deltas (`type: "text_delta"`, `payload.text`) are coalesced per session for ~50 ms or 4 KB
    and sent live as a `stream {sid, topic, ev}` frame, never stored in the outbox; a non-delta
    event of the session flushes the pending delta first (order kept). Offline or under lag
    (outbox at or above `lag_rows`) a coalesced delta is dropped and counted; final entries are
    never dropped. Past `cap` rows finals are still kept and a banner is set (deltas stop at
    `lag_rows` long before), so the outbox is bounded by the lag window plus finals.
  * Delivery is at least once from the last core ack: on (re)connect `welcome.ack` rewinds the
    send cursor; acks delete rows. A stalled ack (no progress across a heartbeat) rewinds too.
    Reconnect uses exponential backoff with full jitter.
  * Commands carry an idempotency key and an expiry: a `started` record is written before the
    handler runs; a seen key is answered with its recorded status, or `unknown` if it was only
    started (crash mid-apply), so it is never applied twice, also across restarts; an expired command is answered
    `expired` and not applied. The handler (`:command_handler`, `fn cmd -> result end`) runs
    in this process and must be quick.
  * Wire version: hello sends `:proto` (default current); `welcome.proto` is the negotiated
    version and is kept in the state (`status/1`). A 4003 refusal is logged and shown as banner.
  * Blobs are lazy (§9): `put_blob/2` keeps the bytes in the edge blob dir (`:blob_dir`, default
    `edge-blobs/` beside edge.db, never core's zstd `blobs/`) and returns `%{"sha256", "size"}` for the event; core asks for the
    bytes with `blob_get` only when it needs them.
  * Policy snapshot persisted in edge.db; guards read `policy/1` and never wait. Irreversible
    classes call `fresh_check/4`, which answers `{:error, :offline}` while partitioned.
  """
  use GenServer
  @behaviour Polianka.EdgeLink.Adapter
  require Logger
  alias Polianka.EdgeStore
  alias Polianka.EdgeLink.{WS, Ulid}

  @defaults [
    coalesce_ms: 50,
    coalesce_bytes: 4096,
    lag_rows: 5_000,
    cap: 100_000,
    window: 2_000,
    batch: 200,
    ping_ms: 2_000,
    dead_ms: 10_000,
    backoff_ms: 500,
    backoff_max_ms: 15_000,
    connect_timeout: 5_000,
    ack_retention_ms: 3_600_000,
    prune_ms: 60_000
  ]
  @vsn 2
  @page_bytes 4 * 1_048_576

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}, shutdown: 10_000}

  @doc """
  Queue an event for core. A `text_delta` is cast and returns at once; any other event returns
  only after its outbox row is durable in edge.db (or the client failed). Always `{:ok, edge_ulid}`
  so existing `{:ok, _} =` callers never crash; a failure is logged. Use `publish_durable/4` to
  see the failure.
  """
  @impl Polianka.EdgeLink.Adapter
  def publish(client \\ __MODULE__, sid, topic, ev) do
    ev = Map.put_new_lazy(ev, "id", &Ulid.generate/0)
    Polianka.Latency.start(ev["id"])

    case publish_durable(client, sid, topic, ev) do
      {:ok, id} ->
        {:ok, id}

      {:error, e} ->
        Logger.error("edge link publish #{sid}/#{ev["type"]} #{ev["id"]} not durable: #{inspect(e)}")
        {:ok, ev["id"]}
    end
  end

  @doc """
  Like `publish/4`, but a non-delta event that is not durable returns `{:error, {:store, reason}}`
  (edge.db refused the write; the client holds it in memory, retries every heartbeat and shows a
  banner) or `{:error, :timeout | {:down, reason}}`.
  """
  @impl Polianka.EdgeLink.Adapter
  def publish_durable(client \\ __MODULE__, sid, topic, ev) do
    id = ev["id"] || Ulid.generate()
    ev = Map.put(ev, "id", id)

    if ev["type"] == "text_delta" do
      GenServer.cast(client, {:pub, sid, topic, ev})
      {:ok, id}
    else
      call(client, {:pub, sid, topic, ev}, 15_000)
    end
  end

  @doc "Send `ev` as a live `stream` frame at once: never stored, dropped when offline or lagging (the durable event follows)."
  def publish_live(client \\ __MODULE__, sid, topic, ev), do: GenServer.cast(client, {:live, sid, topic, ev})

  @doc """
  Non-blocking publish for callers that must not wait on edge.db (the edge runtime). Durable like
  `publish/4` (same group commit), but the caller gets `{:ok, id}` at once and no waiter is kept.
  A failed write is held in memory and retried by the client, as for `publish/4`.
  """
  @impl Polianka.EdgeLink.Adapter
  def publish_nowait(client \\ __MODULE__, sid, topic, ev) do
    ev = Map.put_new_lazy(ev, "id", &Ulid.generate/0)

    if ev["type"] == "text_delta" do
      GenServer.cast(client, {:pub, sid, topic, ev})
    else
      GenServer.cast(client, {:pubq, sid, topic, ev})
    end

    {:ok, ev["id"]}
  end

  @impl Polianka.EdgeLink.Adapter
  def status(client \\ __MODULE__), do: call(client, :status, 5_000)
  @impl Polianka.EdgeLink.Adapter
  def policy(client \\ __MODULE__), do: call(client, :policy, 5_000)

  @doc "Keep `bytes` on the edge; returns the `%{\"sha256\", \"size\"}` reference to put in an event."
  @impl Polianka.EdgeLink.Adapter
  def put_blob(client \\ __MODULE__, bytes) when is_binary(bytes) do
    case call(client, :blob_dir, 5_000) do
      dir when is_binary(dir) -> {:ok, EdgeStore.blob_put(dir, bytes)}
      e -> e
    end
  end

  @doc "Flush pending coalesced deltas to the outbox now (tests, shutdown)."
  @impl Polianka.EdgeLink.Adapter
  def flush(client \\ __MODULE__), do: call(client, :flush, 5_000)

  @doc "Fresh core check for an irreversible class: `{:ok, bool}`, `{:error, :offline | :timeout}`."
  @impl Polianka.EdgeLink.Adapter
  def fresh_check(client \\ __MODULE__, class, args, timeout \\ 5_000),
    do: call(client, {:check, class, args, timeout}, timeout + 1_000)

  @doc """
  Synchronous tool round trip to core (`ToolReqFrame` in, `ToolResFrame` out):
  `{:ok, res}` or `{:error, :offline | :timeout}`. Not durable: use `queue_tool/2` for writes.
  """
  @impl Polianka.EdgeLink.Adapter
  def tool_req(client \\ __MODULE__, frame, timeout) when is_map(frame),
    do: call(client, {:tool_req, frame, timeout}, timeout + 1_000)

  @doc """
  Durably queue a `ToolReqFrame` (edge.db `tool_outbox`) and return `:ok` at once. It is sent
  now if the link is up and re-sent on every (re)connect and every few seconds until core
  answers `tool_res`; a req_id already queued is not queued twice (core dedupes on it too).
  """
  @impl Polianka.EdgeLink.Adapter
  def queue_tool(client \\ __MODULE__, %{"req_id" => id} = frame) when is_binary(id),
    do: call(client, {:queue_tool, frame}, 5_000)

  defp call(c, m, t) do
    GenServer.call(c, m, t)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {r, _} -> {:error, {:down, r}}
  end

  # ---------------------------------------------------------------- server

  defmodule State do
    @moduledoc """
    The link client's state. Flat on purpose: the socket, the framing buffer, the send/ack counters, the
    pending maps and the command queue are read and written together by every message handler, and a
    nested layout would add a copy per update without hiding anything.
    """
    # credo:disable-for-this-file Credo.Check.Warning.StructFieldAmount
    @enforce_keys [:o, :db, :down_since]
    defstruct [
      :o,
      :db,
      :sock,
      :frag,
      :stall,
      :banner,
      :core_behind,
      :proto,
      :refused,
      :store_err,
      :down_since,
      vsn: 2,
      buf: "",
      up: false,
      acked: 0,
      sent: 0,
      count: 0,
      pending: %{},
      dropped: 0,
      attempt: 0,
      last_rx: 0,
      checks: %{},
      policy: %{},
      connects: 0,
      pruned_at: 0,
      tool_waits: %{},
      tool_sent: 0,
      unstored: [],
      drain_q: false,
      waiters: [],
      cmd_q: {[], []},
      cmd_run: %{}
    ]
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    o = Keyword.merge(@defaults, Polianka.Config.module_opts(__MODULE__)) |> Keyword.merge(opts)
    db = EdgeStore.open(Keyword.fetch!(o, :db))
    acked = EdgeStore.kv_get(db, "acked") || 0

    st = %State{
      o: Map.new(o),
      db: db,
      acked: acked,
      sent: acked,
      count: EdgeStore.count(db),
      down_since: now(),
      policy: EdgeStore.kv_get(db, "policy") || %{}
    }

    send(self(), :connect)
    Process.send_after(self(), :heartbeat, st.o.ping_ms)
    {:ok, st}
  end

  @impl true
  def code_change(_old, %State{} = st, _extra), do: {:ok, %{st | vsn: @vsn}}
  def code_change(_old, %{} = st, _extra), do: {:ok, struct(State, Map.put(st, :vsn, @vsn))}

  @impl true
  def handle_cast({:pub, sid, topic, %{"type" => "text_delta"} = ev}, st) do
    Polianka.Latency.mark(:client_pub, ev)
    text = to_string(get_in(ev, ["payload", "text"]) || "")

    st =
      case st.pending[sid] do
        %{topic: ^topic} = p ->
          put_in(st.pending[sid], %{p | text: [p.text, text], bytes: p.bytes + byte_size(text)})

        p ->
          st = if p, do: flush_delta(st, sid), else: st
          Process.send_after(self(), {:flush_delta, sid}, st.o.coalesce_ms)
          put_in(st.pending[sid], %{topic: topic, ev: ev, text: text, bytes: byte_size(text)})
      end

    st = if st.pending[sid].bytes >= st.o.coalesce_bytes, do: flush_delta(st, sid), else: st
    {:noreply, pump(st)}
  end

  def handle_cast({:live, sid, topic, ev}, st) do
    st = flush_delta(st, sid)

    st =
      if st.up and st.count < st.o.lag_rows,
        do: tx(st, %{"t" => "stream", "sid" => sid, "topic" => topic, "ev" => ev}),
        else: %{st | dropped: st.dropped + 1}

    {:noreply, st}
  end

  def handle_cast({:pubq, sid, topic, ev}, st) do
    {:noreply, st |> flush_delta(sid) |> enqueue(sid, topic, ev, false) |> pump()}
  end

  def handle_cast({:pub, sid, topic, ev}, st) do
    Polianka.Latency.mark(:client_pub, ev)
    st = flush_delta(st, sid)
    {:noreply, st |> insert(sid, topic, ev, false) |> pump()}
  end

  @impl true
  def handle_call(:status, _f, st), do: call_status(st)

  def handle_call(:blob_dir, _f, st), do: {:reply, blob_dir(st), st}

  def handle_call(:policy, _f, st), do: {:reply, st.policy, st}

  # Group commit: the caller is answered once its event is on disk (durable publish), but
  # concurrent publishers share one transaction. The event waits in `unstored`; the
  # :drain_unstored message is behind every call already in the mailbox, so it commits them
  # all with one fsync, answers each caller, and pumps once. Order is the mailbox order.
  def handle_call({:pub, sid, topic, ev}, from, st) do
    st = st |> flush_delta(sid) |> enqueue(sid, topic, ev, false)
    {:noreply, %{st | waiters: [{from, ev["id"]} | st.waiters]}}
  end

  def handle_call(:flush, _f, st), do: {:reply, :ok, st |> flush_all() |> drain_unstored() |> pump()}

  def handle_call({:check, _c, _a, _t}, _f, %{up: false} = st), do: {:reply, {:error, :offline}, st}

  def handle_call({:check, class, args, t}, from, st), do: call_check(class, args, t, from, st)

  def handle_call({:tool_req, _f, _t}, _from, %{up: false} = st), do: {:reply, {:error, :offline}, st}

  def handle_call({:tool_req, %{"req_id" => id} = f, t}, from, st) when is_binary(id),
    do: call_tool_req(id, f, t, from, st)

  def handle_call({:tool_req, _f, _t}, _from, st), do: {:reply, {:error, :bad_frame}, st}

  def handle_call({:queue_tool, f}, _from, st), do: call_queue_tool(f, st)

  defp call_status(st) do
    {:reply,
     %{
       up: st.up,
       down_since: if(!st.up, do: st.down_since),
       outbox: st.count,
       acked: st.acked,
       dropped_deltas: st.dropped,
       banner: banner(st),
       connects: st.connects,
       proto: st.proto
     }, st}
  end

  defp call_check(class, args, t, from, st) do
    ref = Ulid.generate()
    st = tx(st, %{"t" => "check", "ref" => ref, "class" => class, "args" => args})
    Process.send_after(self(), {:check_timeout, ref}, t)
    {:noreply, put_in(st.checks[ref], from)}
  end

  defp call_tool_req(id, f, t, from, st) do
    ref = make_ref()
    st = tx(st, f)
    Process.send_after(self(), {:tool_timeout, id, ref}, t)
    {:noreply, %{st | tool_waits: Map.update(st.tool_waits, id, [{ref, from}], &[{ref, from} | &1])}}
  end

  defp call_queue_tool(f, st) do
    case EdgeStore.tool_put(st.db, f) do
      :ok ->
        {:reply, :ok, if(st.up, do: tx(st, f), else: st)}

      {:error, e} ->
        Logger.error("edge.db tool_put failed: #{inspect(e)}")
        {:reply, {:error, {:store, e}}, %{st | store_err: e}}
    end
  end

  @impl true
  def handle_info(:drain_unstored, st), do: info_drain(st)

  def handle_info({:flush_delta, sid}, st), do: {:noreply, st |> flush_delta(sid) |> pump()}

  def handle_info({:cmd_done, id, r}, st), do: info_cmd_done(id, r, st)

  def handle_info({:DOWN, ref, :process, _, why}, %{cmd_run: run} = st)
      when (is_tuple(run) and elem(run, 2) == ref) or (is_map(run) and is_map_key(run, ref)),
      do: info_cmd_down(ref, why, st)

  def handle_info(:connect, %{sock: nil} = st), do: info_connect(st)

  def handle_info(:connect, st), do: {:noreply, st}

  def handle_info(:heartbeat, st), do: info_heartbeat(st)

  def handle_info({proto, s, data}, %{sock: {_, s}} = st) when proto in [:tcp, :ssl],
    do: {:noreply, rx(%{st | last_rx: mono()}, data)}

  def handle_info({c, s}, %{sock: {_, s}} = st) when c in [:tcp_closed, :ssl_closed], do: {:noreply, down(st)}
  def handle_info({e, s, _}, %{sock: {_, s}} = st) when e in [:tcp_error, :ssl_error], do: {:noreply, down(st)}

  def handle_info({:check_timeout, ref}, st), do: info_check_timeout(ref, st)

  def handle_info({:tool_timeout, id, ref}, st), do: info_tool_timeout(id, ref, st)

  def handle_info(_, st), do: {:noreply, st}

  defp info_drain(st) do
    st = %{st | drain_q: false} |> drain_unstored()
    reply = if st.unstored == [], do: fn id -> {:ok, id} end, else: fn _ -> {:error, {:store, st.store_err}} end
    for {from, id} <- Enum.reverse(st.waiters), do: GenServer.reply(from, reply.(id))
    {:noreply, pump(%{st | waiters: []})}
  end

  defp info_cmd_done(id, r, st) do
    st = norm_run(st)

    case Enum.find(st.cmd_run, fn {_ref, {i, _pid, _node}} -> i == id end) do
      {ref, _} ->
        Process.demonitor(ref, [:flush])
        {:noreply, %{st | cmd_run: Map.delete(st.cmd_run, ref)} |> then(&cmd_finish(&1, id, r)) |> run_cmd() |> pump()}

      nil ->
        {:noreply, st}
    end
  end

  defp info_cmd_down(ref, why, st) do
    st = norm_run(st)
    {id, _pid, _node} = st.cmd_run[ref]
    r = %{"status" => "failed", "result" => "handler exited: #{inspect(why)}"}
    {:noreply, %{st | cmd_run: Map.delete(st.cmd_run, ref)} |> then(&cmd_finish(&1, id, r)) |> run_cmd() |> pump()}
  end

  defp info_connect(st) do
    case WS.connect(st.o.url, st.o.connect_timeout) do
      {:ok, sock, rest} ->
        st = %{st | sock: sock, buf: "", frag: nil, last_rx: mono(), connects: st.connects + 1}

        st =
          tx(st, %{
            "t" => "hello",
            "proto" => st.o[:proto] || Polianka.Protocol.proto_version(),
            "token" => st.o.token,
            "edge" => st.o.edge,
            # same-machine blob handoff: core reads blob files from this dir (Polianka.Locality)
            "host_id" => Polianka.Locality.host_id(),
            "blob_dir" => Path.expand(blob_dir(st))
          })

        {:noreply, rx(st, rest)}

      {:error, e} ->
        Logger.info("edge link connect failed: #{inspect(e)}")
        {:noreply, reconnect_later(st)}
    end
  end

  defp info_heartbeat(st) do
    Process.send_after(self(), :heartbeat, st.o.ping_ms)
    st = st |> maybe_prune() |> drain_unstored()

    cond do
      st.sock == nil ->
        {:noreply, st}

      mono() - st.last_rx > st.o.dead_ms ->
        Logger.warning("edge link: nothing from core for #{st.o.dead_ms} ms, reconnecting")
        {:noreply, down(st)}

      true ->
        # ack stalled across a whole heartbeat: resend from the ack
        st = if st.up and st.sent > st.acked and st.stall == st.acked, do: %{st | sent: st.acked}, else: st
        st = %{st | stall: st.acked}
        {:noreply, st |> tx(%{"t" => "ping"}) |> pump() |> resend_tools(false)}
    end
  end

  defp info_check_timeout(ref, st) do
    case Map.pop(st.checks, ref) do
      {nil, _} ->
        {:noreply, st}

      {from, checks} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{st | checks: checks}}
    end
  end

  defp info_tool_timeout(id, ref, st) do
    case Map.get(st.tool_waits, id, []) |> List.keyfind(ref, 0) do
      nil ->
        {:noreply, st}

      {_, from} = w ->
        GenServer.reply(from, {:error, :timeout})
        rest = List.delete(st.tool_waits[id], w)

        {:noreply,
         %{st | tool_waits: if(rest == [], do: Map.delete(st.tool_waits, id), else: Map.put(st.tool_waits, id, rest))}}
    end
  end

  @impl true
  def terminate(_r, st) do
    st |> flush_all() |> drain_unstored()
    if st.sock, do: WS.close(st.sock)
    EdgeStore.close(st.db)
  end

  # ---------------------------------------------------------------- outbox

  defp flush_all(st), do: Enum.reduce(Map.keys(st.pending), st, &flush_delta(&2, &1))

  defp flush_delta(st, sid) do
    case Map.pop(st.pending, sid) do
      {nil, _} ->
        st

      {p, pending} ->
        st = %{st | pending: pending}
        # live only (never in the outbox): offline or lagging, the delta is dropped and
        # the durable text_done carries the full text
        ev = put_in(p.ev, ["payload"], Map.put(p.ev["payload"] || %{}, "text", IO.iodata_to_binary(p.text)))

        if st.up and st.count < st.o.lag_rows,
          do: tx(st, %{"t" => "stream", "sid" => sid, "topic" => p.topic, "ev" => ev}),
          else: %{st | dropped: st.dropped + 1}
    end
  end

  # Events wait in `unstored` (in order) while edge.db refuses writes; a new event goes behind
  # them so seq order matches publish order.
  defp insert(st, sid, topic, ev, delta?) do
    drain_unstored(%{st | unstored: st.unstored ++ [{sid, topic, ev, delta?}]})
  end

  defp enqueue(st, sid, topic, ev, delta?) do
    if !st.drain_q, do: send(self(), :drain_unstored)
    %{st | unstored: st.unstored ++ [{sid, topic, ev, delta?}], drain_q: true}
  end

  # Topic for an event published without one (a hub-wide event such as watch.guard has no node
  # and no topic). The outbox column is NOT NULL: one nil-topic row used to make every later
  # write of the group-commit transaction fail, so no event of any session was stored.
  @hub_topic "_hub"
  @doc false
  def norm_topic(topic) when is_binary(topic) and topic != "", do: topic
  def norm_topic(_), do: @hub_topic

  defp norm_row({sid, topic, ev, delta?}),
    do: {if(is_binary(sid), do: sid, else: to_string(sid)), norm_topic(topic), ev, delta?}

  defp drain_unstored(%{unstored: []} = st), do: st

  defp drain_unstored(%{unstored: rows} = st) do
    # sanitised on every drain, so rows already held in memory by an older build drain too
    rows = Enum.map(rows, &norm_row/1)

    case EdgeStore.put_many(st.db, rows) do
      seqs when is_list(seqs) ->
        stored(st, seqs, [])

      {:error, e} ->
        if st.store_err == nil,
          do: Logger.error("edge.db write failed (#{length(rows)} events held in memory, retrying): #{inspect(e)}")

        if constraint?(e), do: drain_each(%{st | store_err: e}, rows), else: %{st | unstored: rows, store_err: e}
    end
  end

  # A constraint failure is deterministic (the same row fails again on every retry): write the
  # rows one by one and drop the rows that can never be stored, so they cannot block the rest.
  defp drain_each(st, rows) do
    {ok, held} =
      Enum.reduce(rows, {[], []}, fn {sid, _t, ev, _d} = row, {ok, held} ->
        case EdgeStore.put_many(st.db, [row]) do
          [seq] ->
            {[seq | ok], held}

          {:error, e} ->
            if constraint?(e) do
              Logger.error("edge.db dropped unstorable event #{sid}/#{ev["type"]} #{ev["id"]}: #{inspect(e)}")
              {ok, held}
            else
              {ok, [row | held]}
            end
        end
      end)

    stored(st, Enum.reverse(ok), Enum.reverse(held))
  end

  defp constraint?(e), do: is_binary(e) and String.contains?(e, "constraint failed")

  defp stored(st, seqs, held) do
    st = %{st | count: st.count + length(seqs), unstored: held}

    st =
      if held == [] and st.store_err != nil,
        do:
          (
            Logger.info("edge.db writable again")
            %{st | store_err: nil}
          ),
        else: st

    if st.count > st.o.cap and st.banner == nil,
      do: Logger.error("edge outbox above #{st.o.cap} rows: core unreachable?")

    %{st | banner: if(st.count > st.o.cap, do: :outbox_full)}
  end

  defp banner(%{refused: r}) when is_binary(r), do: "Core refused this edge: #{r} (upgrade the edge)"

  defp banner(%{store_err: e, unstored: u}) when e != nil,
    do: "Edge store write failing (#{length(u)} events held in memory, retrying): #{inspect(e)}"

  defp banner(%{core_behind: %{ack: a, acked: b, lost: l}}) when is_integer(a),
    do: "Core lost acked events (core ack #{a} < edge ack #{b}; #{l} not recoverable): core.db restored?"

  defp banner(%{banner: :outbox_full, count: n}), do: "Outbox full (#{n} events waiting for core)"

  defp banner(%{up: false, down_since: t}),
    do: "Core offline since #{DateTime.from_unix!(t, :millisecond) |> DateTime.to_iso8601()}"

  defp banner(_), do: nil

  defp pump(%{up: true} = st) do
    room = st.o.window - (st.sent - st.acked)

    case room > 0 && EdgeStore.page(st.db, st.sent, min(room, st.o.batch)) do
      [_ | _] = rows ->
        # core caps frames at 16 MiB: a page over it closed the socket and was resent forever
        rows = cap_page(rows, @page_bytes)
        st = tx(st, %{"t" => "evs", "items" => rows})
        if st.up, do: pump(%{st | sent: List.last(rows)["seq"]}), else: st

      _ ->
        st
    end
  end

  defp pump(st), do: st

  @doc false
  # The leading rows that fit `max` encoded bytes (at least one); a single row over the cap is
  # sent as a stub (long strings cut, else only its identity) so a page never exceeds it.
  def cap_page(rows, max) do
    {acc, _} =
      Enum.reduce_while(rows, {[], 0}, fn r, {acc, n} ->
        r = if acc == [], do: fit_row(r, max), else: r
        b = byte_size(JSON.encode!(r))
        if acc != [] and n + b > max, do: {:halt, {acc, n}}, else: {:cont, {[r | acc], n + b}}
      end)

    Enum.reverse(acc)
  end

  defp fit_row(r, max) do
    n = byte_size(JSON.encode!(r))

    if n <= max do
      r
    else
      ev = r["ev"]
      Logger.error("edge outbox: event #{r["seq"]} is #{n} bytes, over the #{max} byte page cap; sending it truncated")
      cut = Map.put(r, "ev", truncate_strings(ev, div(max, 8)))

      if byte_size(JSON.encode!(cut)) <= max,
        do: cut,
        else:
          Map.put(
            r,
            "ev",
            Map.merge(
              Map.take(if(is_map(ev), do: ev, else: %{}), ["ev", "id", "session_id", "call_id", "name", "ts"]),
              %{"truncated" => true, "bytes" => n}
            )
          )
    end
  end

  defp truncate_strings(s, lim) when is_binary(s) and byte_size(s) > lim,
    do: utf8_prefix(binary_part(s, 0, lim)) <> "… [truncated #{byte_size(s)} bytes]"

  defp truncate_strings(%{} = m, lim), do: Map.new(m, fn {k, v} -> {k, truncate_strings(v, lim)} end)
  defp truncate_strings(l, lim) when is_list(l), do: Enum.map(l, &truncate_strings(&1, lim))
  defp truncate_strings(v, _), do: v

  defp utf8_prefix(b) do
    case :unicode.characters_to_binary(b) do
      {_, ok, _} -> ok
      ok -> ok
    end
  end

  # ---------------------------------------------------------------- frames

  defp rx(st, data) do
    {frames, rest, frag} = WS.decode(st.buf <> data, st.frag)
    st = Enum.reduce(frames, %{st | buf: rest, frag: frag}, &frame/2)
    if st.sock, do: WS.setopts(st.sock, active: :once)
    st
  end

  defp frame(_, %{sock: nil} = st), do: st

  defp frame({:ping, p}, st) do
    WS.send_frame(st.sock, :pong, p)
    st
  end

  defp frame({:close, <<4003::16, r::binary>>}, st) do
    Logger.error("edge link: core refused our wire version: #{r}")
    down(%{st | refused: r})
  end

  defp frame({:close, _}, st), do: down(st)

  defp frame({:text, d}, st) do
    case JSON.decode(d) do
      {:ok, f} -> msg(f, st)
      _ -> st
    end
  end

  defp frame(_, st), do: st

  defp msg(%{"t" => "welcome", "ack" => a} = f, st), do: welcome(f, a, st)

  defp msg(%{"t" => "ack", "seq" => a} = f, st) do
    for n <- f["nacks"] || [], do: Logger.warning("edge link: core refused seq #{n["seq"]}: #{n["reason"]}")
    st |> do_ack(a) |> pump()
  end

  defp msg(%{"t" => "tool_res", "req_id" => id} = f, st) when is_binary(id), do: tool_res(f, id, st)

  defp msg(%{"t" => "policy", "policy" => p}, st), do: set_policy(st, p)

  defp msg(%{"t" => "check_r", "ref" => ref, "ok" => ok}, st), do: check_r(ref, ok, st)

  defp msg(%{"t" => "cmds", "items" => items}, st) when is_list(items) do
    Enum.reduce(items, st, fn
      %{"id" => id} = f, st when is_binary(id) -> accept_cmd(st, id, f)
      _, st -> st
    end)
  end

  defp msg(%{"t" => "blob_get", "ref" => ref, "sha256" => sha}, st), do: blob_get(ref, sha, st)

  defp msg(_, st), do: st

  defp welcome(f, a, st) do
    Logger.info("edge link up (connect ##{st.connects}), core ack #{a}, outbox #{st.count}")
    st = st |> core_behind(a) |> do_ack(a) |> set_policy(f["policy"])
    proto = f["proto"] || st.o[:proto] || Polianka.Protocol.proto_version()

    pump(%{st | up: true, sent: max(a, st.acked), attempt: 0, down_since: nil, stall: nil, proto: proto, refused: nil})
    |> resend_tools(true)
  end

  defp tool_res(f, id, st) do
    # "retry": core could not run it (handler down); keep the durable row for the next resend
    unless f["retry"], do: EdgeStore.tool_del(st.db, id)
    {waits, rest} = Map.pop(st.tool_waits, id, [])
    for {_, from} <- waits, do: GenServer.reply(from, {:ok, f})
    %{st | tool_waits: rest}
  end

  defp blob_get(ref, sha, st) do
    case EdgeStore.blob_get(blob_dir(st), sha) do
      {:ok, bytes} -> tx(st, %{"t" => "blob", "ref" => ref, "sha256" => sha, "data" => Base.encode64(bytes)})
      {:error, e} -> tx(st, %{"t" => "blob", "ref" => ref, "sha256" => sha, "error" => inspect(e)})
    end
  end

  defp check_r(ref, ok, st) do
    case Map.pop(st.checks, ref) do
      {nil, _} ->
        st

      {from, c} ->
        GenServer.reply(from, {:ok, ok == true})
        %{st | checks: c}
    end
  end

  defp blob_dir(st), do: st.o[:blob_dir] || Path.join(Path.dirname(st.o.db), "edge-blobs")

  # Commands for one node run one at a time, in arrival order; commands for different nodes run side
  # by side, so a slow command (a resume waiting for its first start, a model list, a spawn) never holds
  # back Lili's message to another session. A command without a node runs alone (it waits for the running
  # ones and holds back those after it). Each runs in a worker process: the handler (the runtime) may call
  # back into this client (publish) and must never wait on the loop that is waiting on it.
  @max_cmds 16

  defp enqueue_cmd(st, id, cmd), do: run_cmd(%{st | cmd_q: :queue.in({id, cmd}, st.cmd_q)})

  defp cmd_key(%{} = cmd), do: cmd["node"] || cmd["session"] || get_in(cmd, ["args", "session"]) || :global
  defp cmd_key(_), do: :global

  # a hot-loaded client still holds the old state shape (nil, or one {id, pid, ref}): read it as the map
  defp norm_run(%{cmd_run: run} = st) when is_map(run), do: st

  defp norm_run(%{cmd_run: run} = st) do
    case Polianka.Boundary.EdgeRun.parse_cmd_run(run) do
      {:ok, m} ->
        %{st | cmd_run: m}

      {:error, why} ->
        Polianka.Boundary.rejected(:edge_cmd_run, run, why)
        %{st | cmd_run: %{}}
    end
  end

  defp run_cmd(st) do
    st = norm_run(st)
    running = for {_, {_, _, k}} <- st.cmd_run, do: k

    case next_cmd(:queue.to_list(st.cmd_q), running, [], MapSet.new(), false) do
      nil ->
        st

      {{id, cmd}, key, rest} ->
        parent = self()
        h = handler(st)

        {pid, ref} =
          spawn_monitor(fn ->
            r =
              try do
                %{"status" => "applied", "result" => json_safe(h.(cmd))}
              rescue
                e -> %{"status" => "failed", "result" => Exception.message(e)}
              catch
                k, v -> %{"status" => "failed", "result" => "#{k}: #{inspect(v)}"}
              end

            send(parent, {:cmd_done, id, r})
          end)

        run_cmd(%{st | cmd_q: :queue.from_list(rest), cmd_run: Map.put(st.cmd_run, ref, {id, pid, key})})
    end
  end

  # the first queued command that may start now: its node is idle, no earlier queued command has the same
  # node (arrival order per node), and a node-less command waits for everything before it
  defp next_cmd([], _running, _skipped, _keys, _global), do: nil
  defp next_cmd(_q, running, _skipped, _keys, _global) when length(running) >= @max_cmds, do: nil

  defp next_cmd([{_id, cmd} = item | rest], running, skipped, keys, global) do
    key = cmd_key(cmd)

    blocked =
      global or key in running or (key == :global and (running != [] or skipped != [])) or MapSet.member?(keys, key) or
        :global in running

    if blocked do
      next_cmd(rest, running, [item | skipped], MapSet.put(keys, key), global or key == :global)
    else
      {item, key, Enum.reverse(skipped) ++ rest}
    end
  end

  defp accept_cmd(st, id, f) do
    case EdgeStore.applied_get(st.db, id) do
      # applied before a crash or not at all: never re-apply, report unknown (review S6)
      %{"status" => "started"} ->
        cmd_result(st, id, %{"status" => "unknown", "dup" => true})

      %{} = r ->
        cmd_result(st, id, Map.put(r, "dup", true))

      nil ->
        if is_integer(f["expires_at"]) and System.os_time(:millisecond) > f["expires_at"] do
          cmd_finish(st, id, %{"status" => "expired"})
        else
          # the 'started' record is durable before the handler runs: exactly once, not at least once
          case EdgeStore.applied_put(st.db, id, %{"status" => "started"}) do
            :ok ->
              enqueue_cmd(st, id, f["cmd"])

            # not durable: do not apply (exactly once needs the record first)
            {:error, e} ->
              cmd_finish(st, id, %{"status" => "failed", "result" => "edge store write failed: #{inspect(e)}"})
          end
        end
    end
  end

  defp cmd_finish(st, id, r) do
    EdgeStore.applied_put(st.db, id, r)
    cmd_result(st, id, r)
  end

  # the answer is an event of the command topic, stored in the outbox like every other event; its id is
  # fixed, so a resent answer is the same event
  defp cmd_result(st, id, rec) do
    p = Map.merge(%{"cmd_id" => id}, Map.take(rec, ["status", "result", "dup"]))
    ev = %{"id" => "res-" <> id, "type" => "command.result", "payload" => p}
    enqueue(st, "cmd:" <> st.o.edge, Polianka.EdgeLink.CmdLog.topic(st.o.edge), ev, false) |> pump()
  end

  defp handler(st),
    do:
      st.o[:command_handler] ||
        fn c ->
          Logger.info("edge command (no handler): #{inspect(c)}")
          nil
        end

  defp json_safe(v) do
    JSON.encode!(v)
    v
  rescue
    _ -> inspect(v)
  end

  defp set_policy(st, p) when is_map(p) and map_size(p) > 0 do
    EdgeStore.kv_put(st.db, "policy", p)
    %{st | policy: p}
  end

  defp set_policy(st, _), do: st

  # welcome.ack below our ack: core.db was restored and lost events we already dropped from
  # the send window. Shout, raise a banner, and re-send what the retention window still holds.
  defp core_behind(st, a) when is_integer(a) and a < st.acked do
    case EdgeStore.unack(st.db, a, st.acked) do
      {:error, e} ->
        Logger.error("edge link: core ack went backwards (#{a} < #{st.acked}) and edge.db unack failed: #{inspect(e)}")
        %{st | core_behind: %{ack: a, acked: st.acked, lost: 0}}

      {first, lost} ->
        core_behind_ok(st, a, first, lost)
    end
  end

  defp core_behind(st, _), do: st

  defp core_behind_ok(st, a, first, lost) do
    Logger.error(
      "edge link: CORE ACK WENT BACKWARDS (core #{a} < edge #{st.acked}): core.db restored? " <>
        "re-sending retained rows from #{inspect(first)}, #{lost} acked events no longer retained"
    )

    %{st | acked: a, sent: a, count: count(st), core_behind: %{ack: a, acked: st.acked, lost: lost}}
  end

  defp count(st) do
    case EdgeStore.count(st.db) do
      n when is_integer(n) -> n
      _ -> st.count
    end
  end

  defp maybe_prune(st) do
    t = now()

    if t - st.pruned_at >= st.o.prune_ms do
      EdgeStore.prune(st.db, t - st.o.ack_retention_ms)
      %{st | pruned_at: t}
    else
      st
    end
  end

  defp do_ack(st, a) when is_integer(a) and a > st.acked do
    # a failed ack write only means rows are re-sent later (at least once): keep going
    with {:error, e} <- EdgeStore.ack(st.db, a), do: Logger.warning("edge.db ack #{a} failed: #{inspect(e)}")
    st = %{st | acked: a, sent: max(st.sent, a), count: count(st)}
    %{st | banner: if(st.count > st.o.cap, do: :outbox_full)}
  end

  defp do_ack(st, _), do: st

  defp tx(%{sock: nil} = st, _), do: st

  defp tx(st, f) do
    case WS.send_frame(st.sock, :text, JSON.encode!(f)) do
      :ok -> st
      _ -> down(st)
    end
  end

  defp down(st) do
    WS.close(st.sock)
    for {_, from} <- st.checks, do: GenServer.reply(from, {:error, :offline})
    for {_, ws} <- st.tool_waits, {_, from} <- ws, do: GenServer.reply(from, {:error, :offline})
    reconnect_later(%{st | sock: nil, up: false, checks: %{}, tool_waits: %{}, down_since: st.down_since || now()})
  end

  defp reconnect_later(st) do
    cap = min(st.o.backoff_max_ms, st.o.backoff_ms * Integer.pow(2, min(st.attempt, 10)))
    Process.send_after(self(), :connect, div(cap, 2) + :rand.uniform(max(div(cap, 2), 1)))
    %{st | attempt: st.attempt + 1}
  end

  @tool_resend_ms 5_000
  # durable tool_req frames: all of them on welcome, then at most every @tool_resend_ms
  defp resend_tools(%{up: true} = st, force) do
    if force or mono() - st.tool_sent >= @tool_resend_ms do
      st = Enum.reduce(EdgeStore.tool_all(st.db), st, fn f, st -> if st.up, do: tx(st, f), else: st end)
      %{st | tool_sent: mono()}
    else
      st
    end
  end

  defp resend_tools(st, _), do: st

  defp now, do: System.os_time(:millisecond)
  defp mono, do: System.monotonic_time(:millisecond)
end
