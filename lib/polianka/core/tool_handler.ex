defmodule Polianka.Core.ToolHandler do
  @moduledoc """
  Core side of the Polianka agent tools: turns a `ToolReqFrame` (forwarded by the edge
  outbox or a `:core` round trip, see `Polianka.Tools`) into events, appends them to
  `Polianka.EventStore`, folds them into a `Polianka.Projection` and returns a
  `ToolResFrame`.

      Polianka.Core.ToolHandler.handle(%{"t" => "tool_req", "req_id" => ulid,
        "tool" => "hub_post", "args" => %{...}, "session_id" => sid, "cwd" => nil})
      #=> %{"t" => "tool_res", "req_id" => ulid, "ok" => true, "text" => ..., "details" => ...}

  Idempotency: every id (event ids, post/result/ask/... ids) and every timestamp is
  derived from `req_id` (timestamps from its ULID time), so a retried frame produces
  byte-identical events. The store dedupes on event id, the projection skips event ids
  it has already applied, and the reply is a pure function of the frame and the
  projection before the call; the last replies are also cached by req_id, so a retry
  returns exactly the first reply.

  The handler is a GenServer (calls are serialized, so the projection read for a reply
  and the append happen atomically). Options of `start_link/1`: `:name` (default
  `__MODULE__`), `:store` (EventStore server, default `Polianka.EventStore`),
  `:projection` (initial state, default `Projection.new/0`), `:topic` (fallback topic).
  `handle/2` takes `server:`, `edge:` (the requesting edge, sets the frame's `"edge"`,
  which becomes `ctx.edge` and the default hub_spawn host) and, for frames without `"topic"`, `topic:`.
  """
  use GenServer
  alias Polianka.Projection
  alias Polianka.Boundary.{Parse, ToolCall}
  alias Polianka.Core.ToolHandler.Tools

  require Logger

  @cache 4096
  # projection checkpoint: row in the store's `checkpoints` table (its `seq` column holds the
  # events rowid covered), written every @ckpt_every applied events / @ckpt_ms and on terminate
  @ckpt_key "__core.tool_handler__"
  @ckpt_version 1
  @ckpt_every 5_000
  @ckpt_ms 60_000
  @slow_ms 250
  # an io task a parked tool call waits on (Tools.io/3) gets this long
  @io_ms 30_000
  # small replay pages so other store callers interleave with the rebuild
  @page 250
  # checkpoint chunk size (uncompressed term bytes); ~0.5 MB compressed, one short read each
  @chunk 2_000_000
  # backoff (ms) for store reads failing under contention before giving up
  @retries [500, 1_000, 2_000, 4_000, 8_000]
  # the boot checkpoint read gets its own long deadline: while the store is busy or
  # restarting it is retried (doubling backoff from @ckpt_backoff, capped at @ckpt_backoff_max)
  # instead of falling back to a full rebuild, which costs far more store time (~48 s over
  # 180K events) than waiting for the store does
  @ckpt_deadline 600_000
  @ckpt_backoff 250
  @ckpt_backoff_max 10_000

  @doc "Checkpoint row key in the store's checkpoints table."
  def checkpoint_key, do: @ckpt_key

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc "Handle one tool_req frame. Returns a ToolResFrame map."
  def handle(frame, opts \\ []) do
    # `edge:` is the link identity the frame arrived on; it beats whatever the frame claims
    frame = if is_map(frame) and is_binary(opts[:edge]), do: Map.put(frame, "edge", opts[:edge]), else: frame
    timeout = opts[:timeout] || call_timeout(frame)

    try do
      GenServer.call(Keyword.get(opts, :server, __MODULE__), {:handle, frame, opts[:topic], now_ms()}, timeout)
    catch
      # a tool that outlives its deadline is an error the caller can retry (same req_id), not a crash
      :exit, {:timeout, _} ->
        Polianka.Counters.fallback(:tool_timeout, is_map(frame) && frame["tool"])
        Logger.warning("tool handler: #{inspect(is_map(frame) && frame["tool"])} timed out after #{timeout} ms")
        req = if is_map(frame), do: frame["req_id"]
        req |> Polianka.Tools.to_res_frame({:error, "tool timed out after #{timeout} ms"}) |> Map.put("retry", true)
    end
  end

  # an explicit resume waits for the host's first start (Tools.resume_ack_ms) after the handler replies
  defp call_timeout(%{"tool" => t}) when t in ["hub_send", "hub_session"], do: Tools.resume_ack_ms() + 15_000
  defp call_timeout(_), do: 15_000

  @doc "The current projection state (for tests and read paths)."
  def projection(server \\ __MODULE__), do: GenServer.call(server, :projection, 5_000)

  @impl true
  def init(opts) do
    st = %{
      store: Keyword.get(opts, :store, Polianka.EventStore),
      proj: Keyword.get(opts, :projection, Projection.new()),
      topic: opts[:topic],
      applied: MapSet.new(),
      replies: %{},
      order: :queue.new(),
      # events rowid fully covered by proj/applied (store-wide, rowid order)
      rowid: 0,
      since_ckpt: 0,
      # a given projection is not derived from the store: never persist it as the store's
      ckpt: Keyword.get(opts, :checkpoint, not Keyword.has_key?(opts, :projection)),
      ckpt_every: Keyword.get(opts, :checkpoint_every, @ckpt_every),
      page: Keyword.get(opts, :page, @page),
      ckpt_get: Keyword.get(opts, :checkpoint_get, &Polianka.EventStore.checkpoint_get/2),
      ckpt_put: Keyword.get(opts, :checkpoint_put, &Polianka.EventStore.checkpoint_put/5),
      ckpt_deadline: Keyword.get(opts, :checkpoint_deadline_ms, @ckpt_deadline),
      ckpt_backoff: Keyword.get(opts, :checkpoint_backoff_ms, @ckpt_backoff),
      last_replay: nil,
      # pid of the in-flight background checkpoint write, if any
      ckpt_pid: nil,
      # tool calls waiting on their io task (see attempt/2) and req_id => ref of those
      parked: %{},
      parked_reqs: %{}
    }

    Process.flag(:trap_exit, true)
    if st.ckpt, do: Process.send_after(self(), :checkpoint_tick, Keyword.get(opts, :checkpoint_ms, @ckpt_ms))

    # Follow every other writer's commits (topic hosts, edge link) so replies never read a stale
    # projection; subscribed before the replay, so nothing falls between replay and live (ids dedupe).
    # PubSub may be restarting (its crash killed us): retry, then replay again for the gap.
    if st.store == Polianka.EventStore and Process.whereis(Polianka.PubSub) &&
         Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) != :ok,
       do: Process.send_after(self(), :resubscribe, Polianka.PubSubSafe.retry_ms())

    # Without a given projection, rebuild it from the store after init returns (never
    # block the supervisor); calls that arrive meanwhile wait in the mailbox.
    if Keyword.get(opts, :replay, not Keyword.has_key?(opts, :projection)),
      do: {:ok, st, {:continue, :replay}},
      else: {:ok, st}
  end

  @impl true
  def handle_continue(:replay, st) do
    t0 = System.monotonic_time(:millisecond)
    {st, from} = restore(st)

    case catch_up(st) do
      {:ok, st2, n} ->
        ms = System.monotonic_time(:millisecond) - t0
        info = %{from: from, events: n, ms: ms, rowid: st2.rowid}
        Logger.info("tool handler: projection #{if from == :checkpoint, do: "restored from checkpoint + #{n} tail events", else: "rebuilt from #{n} events"} in #{ms} ms")
        st2 = %{st2 | last_replay: info}
        # a full rebuild is expensive: persist it so the next boot only replays the tail. In the
        # background: a synchronous write here would hold every call until the store has taken it
        st2 = if from == :full and n > 0, do: checkpoint(st2, :async), else: st2
        {:noreply, st2}

      e ->
        # a half-built projection would answer reads wrongly: crash and let the
        # supervisor retry (its budget bounds a store that stays down)
        exit({:replay_failed, e})
    end
  end

  # {st, :checkpoint | :full}; anything wrong with the stored term means a full rebuild
  defp restore(%{ckpt: false} = st), do: {st, :full}
  defp restore(%{rowid: r} = st) when r > 0, do: {st, :live}

  defp restore(st) do
    case read_checkpoint(st) do
      {rowid, {:tool_handler_ckpt, @ckpt_version, pver, proj, applied}}
      when is_integer(rowid) and is_struct(applied, MapSet) ->
        if pver == proj_version() do
          {%{st | proj: proj, applied: applied, rowid: rowid}, :checkpoint}
        else
          Logger.info("tool handler: checkpoint projection version changed, full rebuild")
          {st, :full}
        end

      nil ->
        {st, :full}

      {:error, e} = other when not is_exception(e) ->
        # still transient after the whole deadline: the store has been unusable for
        # minutes, a full rebuild could not run either; crash and let the supervisor retry
        if transient?(other), do: exit({:checkpoint_unreadable, e})
        Logger.warning("tool handler: unusable checkpoint (#{inspect(other, limit: 5) |> String.slice(0, 200)}), full rebuild")
        {st, :full}

      other ->
        Logger.warning("tool handler: unusable checkpoint (#{inspect(other, limit: 5) |> String.slice(0, 200)}), full rebuild")
        {st, :full}
    end
  end

  # The checkpoint (projection + applied ids, several MB) is stored in chunks of
  # @chunk bytes so no single store read holds the writer for long; the header row
  # under @ckpt_key names the chunk count and the sha256 of the whole binary. A store
  # error (timeout under a boot storm, store restarting) is retried with backoff:
  # giving up on a good checkpoint means a full rebuild, the most expensive thing to
  # put on a contended writer.
  # Each row (header, every chunk) is retried on its own, so a timeout mid-way never
  # re-reads the chunks already fetched; only a corrupt or missing row means a rebuild.
  defp read_checkpoint(st) do
    t0 = System.monotonic_time(:millisecond)
    get = fn key -> ckpt_retry(st, fn -> safe(fn -> st.ckpt_get.(st.store, key) end) end, t0, st.ckpt_backoff, 0) end
    safe(fn -> fetch_checkpoint(get) end)
  end

  defp ckpt_retry(st, f, t0, wait, n) do
    r = f.()
    left = st.ckpt_deadline - (System.monotonic_time(:millisecond) - t0)

    if transient?(r) and left > 0 do
      ms = min(wait, left)
      if n in [0, 3] or rem(n, 10) == 0,
        do: Logger.warning("tool handler: checkpoint read failed (#{inspect(r, limit: 5) |> String.slice(0, 120)}), retry #{n + 1} in #{ms} ms")
      Process.sleep(ms)
      ckpt_retry(st, f, t0, min(wait * 2, @ckpt_backoff_max), n + 1)
    else
      if n > 0 and not transient?(r), do: Logger.info("tool handler: checkpoint read ok after #{n} retries")
      r
    end
  end

  # store busy, restarting or a call timing out: worth waiting for, never a reason to rebuild
  @doc false
  def transient?({:error, e}) when e in [:timeout, :starting, :busy, :noproc, :wedged], do: true
  def transient?({:error, {k, _}}) when k in [:down, :timeout, :noproc, :shutdown, :normal, :busy], do: true
  def transient?({:error, %{message: m}}) when is_binary(m), do: m =~ ~r/busy|locked/i
  def transient?(_), do: false

  defp fetch_checkpoint(get) do
    case get.(@ckpt_key) do
      {rowid, {:tool_handler_ckpt_chunked, @ckpt_version, pver, n, sha}} ->
        with {:ok, bins} <- fetch_chunks(get, n, rowid) do
          bin = IO.iodata_to_binary(bins)

          if :crypto.hash(:sha256, bin) == sha do
            {proj, applied} = :erlang.binary_to_term(bin)
            {rowid, {:tool_handler_ckpt, @ckpt_version, pver, proj, applied}}
          else
            {:corrupt, :chunk_hash}
          end
        end

      other ->
        other
    end
  end

  defp fetch_chunks(get, n, rowid) do
    Enum.reduce_while(0..(n - 1)//1, {:ok, []}, fn i, {:ok, acc} ->
      case get.(chunk_key(i)) do
        {^rowid, bin} when is_binary(bin) -> {:cont, {:ok, [acc, bin]}}
        {:error, _} = e -> {:halt, e}
        other -> {:halt, {:corrupt, {:chunk, i, other && elem(other, 0)}}}
      end
    end)
  end

  defp chunk_key(i), do: "#{@ckpt_key}/#{i}"

  # retry `f` while the store is busy or restarting (timeout / down / starting), with backoff;
  # anything else (a corrupt row) is final
  defp retry(f, [ms | rest]) do
    case f.() do
      {:error, e} when e in [:timeout, :starting] or (is_tuple(e) and elem(e, 0) == :down) ->
        Logger.warning("tool handler: store read failed (#{inspect(e, limit: 5) |> String.slice(0, 120)}), retry in #{ms} ms")
        Process.sleep(ms)
        retry(f, rest)

      r ->
        r
    end
  end

  defp retry(f, []), do: f.()

  defp write_checkpoint(st, term) do
    {:tool_handler_ckpt, v, pver, proj, applied} = term
    write_checkpoint_bin(st.ckpt_put, st.store, st.rowid, v, pver, :erlang.term_to_binary({proj, applied}))
  end

  defp write_checkpoint_bin(put, store, rowid, v, pver, bin) do
    chunks = for <<c::binary-size(@chunk) <- bin>>, do: c
    rest = binary_part(bin, length(chunks) * @chunk, byte_size(bin) - length(chunks) * @chunk)
    chunks = if rest == "", do: chunks, else: chunks ++ [rest]

    # chunks first, header last: a crash in between leaves an old header whose rowid
    # no longer matches the chunks, which reads as corrupt (full rebuild), never wrong
    with :ok <-
           chunks
           |> Enum.with_index()
           |> Enum.reduce_while(:ok, fn {c, i}, :ok ->
             case put.(store, chunk_key(i), rowid, c, 30_000) do
               {:error, _} = e -> {:halt, e}
               _ -> {:cont, :ok}
             end
           end) do
      put.(store, @ckpt_key, rowid,
        {:tool_handler_ckpt_chunked, v, pver, length(chunks), :crypto.hash(:sha256, bin)}, 30_000)
    end
  end

  # Apply every event with rowid > st.rowid, one small store call per page.
  defp catch_up(st), do: catch_up(st, 0)

  defp catch_up(st, n) do
    sql = "SELECT #{Enum.join(Polianka.EventStore.Sql.event_cols(), ", ")} FROM events WHERE rowid > ?1 ORDER BY rowid LIMIT ?2"

    case retry(fn -> Polianka.EventStore.Reader.q(st.store, sql, [st.rowid, st.page], 10_000) end, @retries) do
      {:ok, []} ->
        {:ok, st, n}

      {:ok, rows} ->
        {proj, applied, k} =
          Enum.reduce(rows, {st.proj, st.applied, 0}, fn row, {proj, applied, k} ->
            ev = Polianka.EventStore.Reader.decode(row)

            if MapSet.member?(applied, ev["id"]),
              do: {proj, applied, k},
              else: {Projection.apply(proj, ev), MapSet.put(applied, ev["id"]), k + 1}
          end)

        st = %{st | proj: proj, applied: applied, rowid: hd(List.last(rows)), since_ckpt: st.since_ckpt + k}
        # let the store writer and other schedulers' callers in between pages
        :erlang.yield()
        if length(rows) < st.page, do: {:ok, st, n + k}, else: catch_up(st, n + k)

      e ->
        e
    end
  end

  # Pure version of catch_up/2 for the background writer: applies the store tail after `rowid`
  # to the writer's own copy of the projection and returns the events it applied, in rowid order.
  defp tail_copy(store, page, rowid, proj, applied, acc) do
    sql = "SELECT #{Enum.join(Polianka.EventStore.Sql.event_cols(), ", ")} FROM events WHERE rowid > ?1 ORDER BY rowid LIMIT ?2"

    case retry(fn -> Polianka.EventStore.Reader.q(store, sql, [rowid, page], 10_000) end, @retries) do
      {:ok, []} ->
        {:ok, %{rowid: rowid, proj: proj, applied: applied, events: Enum.reverse(acc)}}

      {:ok, rows} ->
        {proj, applied, fresh, last} =
          Enum.reduce(rows, {proj, applied, [], rowid}, fn row, {proj, applied, fresh, _last} ->
            ev = Polianka.EventStore.Reader.decode(row)

            if MapSet.member?(applied, ev["id"]),
              do: {proj, applied, fresh, hd(row)},
              else: {Projection.apply(proj, ev), MapSet.put(applied, ev["id"]), [ev | fresh], hd(row)}
          end)

        acc = fresh ++ acc

        if length(rows) < page,
          do: {:ok, %{rowid: last, proj: proj, applied: applied, events: Enum.reverse(acc)}},
          else: tail_copy(store, page, last, proj, applied, acc)

      e ->
        e
    end
  end

  defp background_checkpoint(put, store, page, rowid, proj, applied, v, pver) do
    case tail_copy(store, page, rowid, proj, applied, []) do
      {:ok, %{rowid: r, proj: p, applied: a, events: evs}} ->
        case ok_or_error(write_checkpoint_bin(put, store, r, v, pver, :erlang.term_to_binary({p, a}))) do
          :ok -> {:ok, %{rowid: r, events: evs}}
          {:error, _} = e -> e
        end

      e ->
        e
    end
  end

  # the background writer read the store tail up to `rowid`: apply the events live PubSub missed
  defp merge_tail(st, rowid, events) do
    st =
      Enum.reduce(events, st, fn ev, st ->
        if MapSet.member?(st.applied, ev["id"]),
          do: st,
          else: %{st | proj: Projection.apply(st.proj, ev), applied: MapSet.put(st.applied, ev["id"])}
      end)

    %{st | rowid: max(st.rowid, rowid)}
  end

  # Catch up to the store's current end (live events reach us via PubSub without a rowid, so the
  # covered rowid is only known after reading the tail; ids dedupe), then persist.
  defp checkpoint(st), do: checkpoint(st, :sync)

  defp ok_or_error({:error, _} = e), do: e
  defp ok_or_error(_), do: :ok

  # a synchronous write (shutdown, tests) supersedes a background one: two writers on the same
  # keys could interleave chunks of different rowids
  defp stop_writer(%{ckpt_pid: pid} = st) when is_pid(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> :ok
    after
      5_000 -> :ok
    end

    %{st | ckpt_pid: nil}
  end

  defp stop_writer(st), do: st

  defp checkpoint(%{ckpt: false} = st, _), do: st
  # a write is still running (slow store): the next tick retries, `since_ckpt` keeps counting
  defp checkpoint(%{ckpt_pid: pid} = st, :async) when is_pid(pid), do: st

  defp checkpoint(st, :sync) do
    st = stop_writer(st)

    case safe(fn -> catch_up(st) end) do
      {:ok, st, _} ->
        term = {:tool_handler_ckpt, @ckpt_version, proj_version(), st.proj, st.applied}

        case safe(fn -> write_checkpoint(st, term) end) do
          {:error, e} -> Logger.warning("tool handler: checkpoint failed: #{inspect(e)}")
          _ -> :ok
        end

        %{st | since_ckpt: 0}

      e ->
        Logger.warning("tool handler: checkpoint catch-up failed: #{inspect(e)}")
        st
    end
  end

  # This process serves every core tool, so a background checkpoint only copies the projection
  # here (about 18 ms for 80 MB, measured) and hands it to a writer. The writer reads the store
  # tail (with its retries), encodes (88-240 ms for 80 MB) and writes. The tail events come back
  # with its result and are merged in the DOWN handler (ids dedupe).
  defp checkpoint(st, :async) do
    t0 = now_ms()
    store = st.store
    rowid = st.rowid
    applied = st.applied
    proj = st.proj
    page = st.page
    pver = proj_version()
    put = st.ckpt_put

    {pid, _ref} =
      spawn_monitor(fn ->
        exit({:ckpt_done, safe(fn -> background_checkpoint(put, store, page, rowid, proj, applied, @ckpt_version, pver) end)})
      end)

    ms = now_ms() - t0
    if ms >= 100, do: Logger.warning("tool handler: checkpoint copy took #{ms} ms")
    %{st | since_ckpt: 0, ckpt_pid: pid}
  end

  # the projection's term shape is tied to its code: any change invalidates old checkpoints
  defp proj_version, do: Projection.module_info(:md5)

  defp safe(f) do
    f.()
  rescue
    e -> {:error, e}
  catch
    :exit, r -> {:error, r}
  end

  @doc "How the last replay went: %{from: :checkpoint | :full, events: n, ms: ms, rowid: r}."
  def last_replay(server \\ __MODULE__), do: GenServer.call(server, :last_replay, 5_000)

  @doc "Write a checkpoint now (tests, shutdown hooks)."
  def checkpoint_now(server \\ __MODULE__), do: GenServer.call(server, :checkpoint_now, 60_000)

  @impl true
  # only once the projection is complete (a crash mid-replay must not trigger a rebuild here)
  def terminate(_reason, %{last_replay: %{}} = st), do: checkpoint(st)
  def terminate(_reason, _st), do: :ok

  @impl true
  def handle_info({:appended, topic, events}, st) do
    fresh = Enum.reject(events, &MapSet.member?(st.applied, &1["id"]))
    st =
      Enum.reduce(fresh, st, fn ev, st ->
        %{st | proj: Projection.apply(st.proj, ev), applied: MapSet.put(st.applied, ev["id"]), since_ckpt: st.since_ckpt + 1}
      end)

    # G31/C41: Lili's start-card answers launch, cancel or retry the session proposal
    st =
      case Polianka.Core.ToolHandler.Tools.start_card_followups(st.proj, topic, fresh) do
        [] -> st
        evs ->
          case append(st, topic, evs) do
            {:ok, st} -> st
            _ -> st
          end
      end

    {:noreply, maybe_checkpoint(st)}
  end

  def handle_info(:checkpoint_tick, st) do
    Process.send_after(self(), :checkpoint_tick, @ckpt_ms)
    {:noreply, if(st.since_ckpt > 0, do: checkpoint(st, :async), else: st)}
  end

  def handle_info({:DOWN, _ref, :process, pid, reason}, %{ckpt_pid: pid} = st) do
    case reason do
      {:ckpt_done, {:ok, %{rowid: r, events: evs}}} ->
        {:noreply, merge_tail(%{st | ckpt_pid: nil}, r, evs)}

      {:ckpt_done, {:error, e}} ->
        Logger.warning("tool handler: checkpoint failed: #{inspect(e, limit: 5)}")
        # a write that failed leaves the old checkpoint in place: count the events as unwritten again
        {:noreply, %{st | ckpt_pid: nil, since_ckpt: max(st.since_ckpt, 1)}}

      other ->
        Logger.warning("tool handler: checkpoint writer died: #{inspect(other, limit: 5)}")
        {:noreply, %{st | ckpt_pid: nil, since_ckpt: max(st.since_ckpt, 1)}}
    end
  end

  def handle_info({:io_done, ref, key, result}, st), do: resume_parked(ref, key, result, st)

  # the io task never answered: run the build on with the default for that step
  def handle_info({:io_timeout, ref, key}, st) do
    case Map.get(parked(st), ref) do
      nil ->
        {:noreply, st}

      t ->
        Process.exit(t.pid, :kill)
        Logger.warning("tool handler: #{t.frame["tool"]}: io #{inspect(key, limit: 5)} timed out after #{t.io_ms} ms, using its default")
        resume_parked(ref, key, :error, st)
    end
  end

  def handle_info({:EXIT, _pid, reason}, st) when reason not in [:normal], do: {:stop, reason, st}

  def handle_info(:resubscribe, st) do
    if Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) == :ok do
      {:noreply, st, {:continue, :replay}}
    else
      Process.send_after(self(), :resubscribe, Polianka.PubSubSafe.retry_ms())
      {:noreply, st}
    end
  end

  def handle_info(_msg, st), do: {:noreply, st}

  @impl true
  def handle_call(:projection, _from, st), do: {:reply, st.proj, st}
  def handle_call(:last_replay, _from, st), do: {:reply, st.last_replay, st}
  def handle_call(:checkpoint_now, _from, st), do: {:reply, :ok, checkpoint(st)}

  def handle_call({:handle, frame, topic}, from, st), do: handle_call({:handle, frame, topic, now_ms()}, from, st)

  def handle_call({:handle, frame, topic, sent_ms}, from, st) do
    req_id = is_map(frame) && frame["req_id"]

    case is_binary(req_id) && Map.fetch(st.replies, req_id) do
      {:ok, reply} ->
        {:reply, reply, st}

      _ ->
        # a retry of a call that waits on its file or cross-process work joins that call
        # instead of running the build a second time
        with true <- is_binary(req_id),
             {:ok, ref} <- Map.fetch(parked_reqs(st), req_id),
             %{} = t <- Map.get(parked(st), ref) do
          {:noreply, put_parked(st, ref, %{t | froms: [from | t.froms]})}
        else
          _ ->
            t = %{froms: [from], frame: frame, topic: topic, queue_ms: max(now_ms() - sent_ms, 0), run_ms: 0, io: %{}}
            attempt(t, st)
        end
    end
  end

  # Slow file and cross-process work inside a tool (an attachment upload, a hand-written
  # report.json, the root server's wake queue) must not hold this one process: the build asks for
  # it through Tools.io/3, which throws the first time. The call is parked, the work runs in its
  # own process and the build runs again with the answer cached. A build only does idempotent
  # work before its io (commands are keyed by the call, rows are reset per attempt).
  defp attempt(t, st) do
    t0 = now_ms()
    Process.put(:pk_io, t.io)
    Process.delete(:pk_await)

    out =
      try do
        {:done, run(t.frame, t.topic || st.topic, st)}
      catch
        :throw, {:pk_io_needed, key, fun, ms} -> {:park, key, fun, ms}
      after
        Process.delete(:pk_io)
      end

    t = %{t | run_ms: t.run_ms + (now_ms() - t0)}

    case out do
      {:done, {reply, st}} -> finish(t, reply, st)
      {:park, key, fun, ms} -> park(t, key, fun, ms, st)
    end
  end

  defp finish(t, reply, st) do
    slow_call(t.frame, t.queue_ms, t.run_ms)
    req_id = is_map(t.frame) && t.frame["req_id"]
    st = if is_binary(req_id), do: Map.put(st, :parked_reqs, Map.delete(parked_reqs(st), req_id)), else: st

    case {Process.delete(:pk_await), reply["ok"]} do
      {[_ | _] = idems, true} ->
        # explicit resumes: wait for the host's answer off this process, then reply
        froms = t.froms
        start_task(fn -> r = await_resumes(reply, idems); Enum.each(froms, &GenServer.reply(&1, r)) end)
        {:noreply, st}

      _ ->
        Enum.each(t.froms, &GenServer.reply(&1, reply))
        {:noreply, if(is_binary(req_id), do: remember(st, req_id, reply), else: st)}
    end
  end

  # Slow tool work runs under the Polianka.Tasks Task.Supervisor, never in this process. Each
  # task has a deadline: io tasks the io_timeout timer below, resumes await_resumes' own wait.
  # Without the supervisor (a bare test server) it falls back to a plain process.
  defp start_task(fun) do
    case Process.whereis(Polianka.Tasks) && Task.Supervisor.start_child(Polianka.Tasks, fun) do
      {:ok, pid} -> pid
      _ -> spawn(fun)
    end
  end

  defp park(t, key, fun, ms, st) do
    Process.delete(:pk_await)
    ref = make_ref()
    me = self()

    pid =
      start_task(fn ->
        r = Polianka.Safe.run(:tool_io, fn -> {:ok, fun.()} end, :error)
        send(me, {:io_done, ref, key, r})
      end)

    ms = ms || @io_ms
    timer = Process.send_after(self(), {:io_timeout, ref, key}, ms)
    req_id = is_map(t.frame) && t.frame["req_id"]
    st = if is_binary(req_id), do: Map.put(st, :parked_reqs, Map.put(parked_reqs(st), req_id, ref)), else: st
    {:noreply, put_parked(st, ref, Map.merge(t, %{pid: pid, timer: timer, io_ms: ms}))}
  end

  defp resume_parked(ref, key, result, st) do
    case Map.pop(parked(st), ref) do
      {nil, _} ->
        {:noreply, st}

      {t, rest} ->
        Process.cancel_timer(t.timer)
        attempt(%{t | io: Map.put(t.io, key, result)}, Map.put(st, :parked, rest))
    end
  end

  defp parked(st), do: Map.get(st, :parked, %{})
  defp parked_reqs(st), do: Map.get(st, :parked_reqs, %{})
  defp put_parked(st, ref, t), do: Map.put(st, :parked, Map.put(parked(st), ref, t))

  defp now_ms, do: System.monotonic_time(:millisecond)

  @doc false
  # A start failure replaces the tool's success with "resume failed: <reason>"; no answer by the
  # deadline keeps the success, marked as still starting.
  def await_resumes(reply, idems) do
    deadline = now_ms() + Tools.resume_ack_ms()

    Enum.reduce_while(Enum.reverse(idems), reply, fn idem, acc ->
      case Tools.await_ack(Tools.edge_core(), idem, deadline) do
        :ok -> {:cont, acc}
        :pending -> {:halt, Map.update(acc, "text", nil, &"#{&1}\n(the host has not confirmed the start yet)")}
        {:error, e} ->
          e = if String.starts_with?(e, "resume failed"), do: e, else: "resume failed: " <> e
          {:halt, Polianka.Tools.to_res_frame(reply["req_id"], {:error, e})}
      end
    end)
  end

  # Every core tool runs inside this one process, so a slow call (or a long wait in its mailbox)
  # delays every other agent's tool call: say so, with the split between waiting and working.
  defp slow_call(frame, queue_ms, run_ms) do
    :telemetry.execute([:polianka, :tool_handler, :call], %{queue_ms: queue_ms, run_ms: run_ms}, %{tool: frame["tool"]})

    if queue_ms + run_ms >= @slow_ms,
      do: Logger.warning("tool handler: slow #{frame["tool"]}: queued #{queue_ms} ms, ran #{run_ms} ms")
  end

  defp run(frame, topic, st) do
    req_id = frame["req_id"]

    with :ok <- check(frame),
         ctx = Tools.ctx(frame, topic, st.proj),
         :ok <- if(is_binary(ctx.topic), do: :ok, else: {:error, "#{frame["tool"]}: unknown topic"}),
         {:ok, events, result} <- build_deferred(frame, ctx, st),
         {:ok, st} <- append(st, ctx.topic, events, Process.get(:pk_cmd_rows, [])) do
      push_cmds()
      {Polianka.Tools.to_res_frame(req_id, {:ok, result}), st}
    else
      {:error, msg} -> {Polianka.Tools.to_res_frame(req_id, {:error, to_string(msg)}), st}
    end
  rescue
    e -> {Polianka.Tools.to_res_frame(frame["req_id"], {:error, "#{frame["tool"]}: #{Exception.message(e)}"}), st}
  after
    Process.delete(:pk_cmd_rows)
    Process.delete(:pk_cmd_store)
  end

  defp build_deferred(frame, ctx, st) do
    Process.put(:pk_cmd_rows, [])
    # kill switch: `config :polianka, single_commit_cmds: false` restores the separate command commit
    if Polianka.Config.get(:single_commit_cmds), do: Process.put(:pk_cmd_store, st.store)
    case Polianka.Boundary.ToolArgs.parse_tool_args(frame["args"]) do
      {:ok, args} ->
        # shadow: the args struct parser counts what it would refuse; the builders still read the map
        case Parse.check(:tool_call, args, &ToolCall.parse(frame["tool"], &1)) do
          {:error, _} -> if Parse.strict?(:tool_call), do: {:error, "bad #{frame["tool"]} args"}, else: build_tool(frame, args, ctx)
          {:ok, _} -> build_tool(frame, args, ctx)
        end

      {:error, msg} ->
        Polianka.Boundary.rejected(:tool_args, frame["args"], msg)
        {:error, msg}
    end
  end

  defp build_tool(frame, args, ctx), do: Tools.build(frame["tool"], args, ctx) |> Tools.close_cancelled_proposals(ctx)

  defp push_cmds do
    for {"edge_cmd", _, _, c} <- Enum.reverse(Process.get(:pk_cmd_rows, [])),
        do: Polianka.EdgeLink.Core.push_command(c, Tools.edge_core())
  end

  defp check(%{"t" => "tool_req", "req_id" => r, "tool" => t, "session_id" => s})
       when is_binary(r) and is_binary(t) and is_binary(s),
       do: :ok

  defp check(_), do: {:error, "bad tool_req frame"}

  defp append(st, topic, events), do: append(st, topic, events, [])

  defp append(st, _topic, [], []), do: {:ok, st}

  defp append(st, _topic, [], rows) do
    case Polianka.EventStore.entity_put_many(st.store, rows) do
      :ok -> {:ok, st}
      {:error, e} -> {:error, "event store: #{inspect(e)}"}
      other -> {:error, "event store: #{inspect(other)}"}
    end
  end

  defp append(st, topic, events, rows) do
    case Polianka.EventStore.append_with_entities(st.store, topic, events, rows) do
      {:ok, seqs} -> {:ok, project(st, topic, Enum.zip(events, seqs))}
      seqs when is_list(seqs) -> {:ok, project(st, topic, Enum.zip(events, seqs))}
      {:error, e} -> {:error, "event store: #{inspect(e)}"}
    end
  end

  defp project(st, topic, pairs) do
    Enum.reduce(pairs, st, fn {ev, seq}, st ->
      if MapSet.member?(st.applied, ev["id"]) do
        st
      else
        ev = ev |> Map.put("topic", topic) |> Map.put("seq", seq) |> Map.put_new("received_at", ev["ts"])
        Polianka.Core.Indexes.note(topic, [ev])
        %{st | proj: Projection.apply(st.proj, ev), applied: MapSet.put(st.applied, ev["id"]), since_ckpt: st.since_ckpt + 1}
      end
    end)
    |> maybe_checkpoint()
  end

  defp maybe_checkpoint(%{since_ckpt: n, ckpt_every: e} = st) when n >= e, do: checkpoint(st, :async)
  defp maybe_checkpoint(st), do: st

  defp remember(st, req_id, reply) do
    order = :queue.in(req_id, st.order)
    st = %{st | replies: Map.put(st.replies, req_id, reply), order: order}

    if map_size(st.replies) > @cache do
      {{:value, old}, order} = :queue.out(st.order)
      %{st | replies: Map.delete(st.replies, old), order: order}
    else
      st
    end
  end
end
