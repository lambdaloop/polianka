defmodule Polianka.Topic.Tools do
  @moduledoc """
  Runs one agent tool call against a projection and appends its events: the work the global
  `Polianka.Core.ToolHandler` did, now shared by it and by `Polianka.Topic.Server` (flag
  `:tools_per_topic`).

  The host process (a GenServer) keeps a small state `ts` from `new/0` and passes itself in as `hst`
  with a callback map `h`:

    * `proj: (hst -> projection)`      the projection the tool reads
    * `store: (hst -> store)`          the event store (entity rows, edge commands)
    * `append: (hst, topic, events, rows -> {:ok, hst} | {:error, msg})` commits events and rows
      and folds the events into the host's projection
    * `topic: (hst -> topic | nil)`    fallback topic for frames without one
    * `per_topic: boolean`             `proj` holds one topic only (other topics are read via Lookup)

  Every function returns the new `{ts, hst}` with either a reply or `:noreply` (the call parked
  on slow io, see `attempt/5`). Replies are cached by `req_id` (512 per host), so a retried call
  returns exactly its first reply.

  Slow file and cross-process work inside a tool (an attachment upload, a hand-written report.json,
  the root server's wake queue) must not hold the host: the build asks for it through `Tools.io/3`,
  which throws the first time. The call is parked, the work runs in its own process and the build
  runs again with the answer cached. A build only does idempotent work before its io (commands are
  keyed by the call, rows are reset per attempt).
  """
  alias Polianka.Boundary.{Parse, ToolCall}
  alias Polianka.Core.ToolHandler.Tools
  require Logger

  @cache 512
  @slow_ms 250
  # an io task a parked tool call waits on (Tools.io/3) gets this long
  @io_ms 30_000

  def new, do: %{replies: %{}, order: :queue.new(), parked: %{}, parked_reqs: %{}}

  @doc "Cache size per host (replies kept by req_id)."
  def cache_size, do: @cache

  @doc """
  Handle one `tool_req` frame (`{frame, topic, sent_ms}`) sent by `from`.
  `{:reply, reply, ts, hst}` or `{:noreply, ts, hst}` (the reply goes to `from` later).
  """
  def call({frame, topic, sent_ms}, from, ts, hst, h) do
    req_id = is_map(frame) && frame["req_id"]

    case is_binary(req_id) && Map.fetch(ts.replies, req_id) do
      {:ok, reply} ->
        {:reply, reply, ts, hst}

      _ ->
        # a retry of a call that waits on its file or cross-process work joins that call
        with true <- is_binary(req_id),
             {:ok, ref} <- Map.fetch(ts.parked_reqs, req_id),
             %{} = t <- Map.get(ts.parked, ref) do
          {:noreply, %{ts | parked: Map.put(ts.parked, ref, %{t | froms: [from | t.froms]})}, hst}
        else
          _ ->
            t = %{froms: [from], frame: frame, topic: topic, queue_ms: max(now_ms() - sent_ms, 0), run_ms: 0, io: %{}}
            attempt(t, ts, hst, h)
        end
    end
  end

  @doc "The io task of a parked call answered."
  def io_done(ref, key, result, ts, hst, h), do: resume(ref, key, result, ts, hst, h)

  @doc "The io task never answered: run the build on with the default for that step."
  def io_timeout(ref, key, ts, hst, h) do
    case Map.get(ts.parked, ref) do
      nil ->
        {:noreply, ts, hst}

      t ->
        Process.exit(t.pid, :kill)
        Logger.warning("tool handler: #{t.frame["tool"]}: io #{inspect(key, limit: 5)} timed out after #{t.io_ms} ms, using its default")
        resume(ref, key, :error, ts, hst, h)
    end
  end

  defp attempt(t, ts, hst, h) do
    t0 = now_ms()
    Process.put(:pk_io, t.io)
    Process.delete(:pk_await)

    out =
      try do
        {:done, run(t.frame, t.topic || h.topic.(hst), hst, h)}
      catch
        :throw, {:pk_io_needed, key, fun, ms} -> {:park, key, fun, ms}
      after
        Process.delete(:pk_io)
      end

    t = %{t | run_ms: t.run_ms + (now_ms() - t0)}

    case out do
      {:done, {reply, hst}} -> finish(t, reply, ts, hst)
      {:park, key, fun, ms} -> park(t, key, fun, ms, ts, hst)
    end
  end

  defp finish(t, reply, ts, hst) do
    slow_call(t.frame, t.queue_ms, t.run_ms)
    req_id = is_map(t.frame) && t.frame["req_id"]
    ts = if is_binary(req_id), do: %{ts | parked_reqs: Map.delete(ts.parked_reqs, req_id)}, else: ts

    case {Process.delete(:pk_await), reply["ok"]} do
      {[_ | _] = idems, true} ->
        # explicit resumes: wait for the host's answer off this process, then reply
        froms = t.froms
        start_task(fn -> r = await_resumes(reply, idems); Enum.each(froms, &GenServer.reply(&1, r)) end)
        {:noreply, ts, hst}

      _ ->
        Enum.each(t.froms, &GenServer.reply(&1, reply))
        {:noreply, if(is_binary(req_id), do: remember(ts, req_id, reply), else: ts), hst}
    end
  end

  # Slow tool work runs under the Polianka.Tasks Task.Supervisor, never in the host. Each task has a
  # deadline: io tasks the io_timeout timer, resumes await_resumes' own wait. Without the supervisor
  # (a bare test server) it falls back to a plain process.
  defp start_task(fun) do
    case Process.whereis(Polianka.Tasks) && Task.Supervisor.start_child(Polianka.Tasks, fun) do
      {:ok, pid} -> pid
      _ -> spawn(fun)
    end
  end

  defp park(t, key, fun, ms, ts, hst) do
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
    ts = if is_binary(req_id), do: %{ts | parked_reqs: Map.put(ts.parked_reqs, req_id, ref)}, else: ts
    {:noreply, %{ts | parked: Map.put(ts.parked, ref, Map.merge(t, %{pid: pid, timer: timer, io_ms: ms}))}, hst}
  end

  defp resume(ref, key, result, ts, hst, h) do
    case Map.pop(ts.parked, ref) do
      {nil, _} ->
        {:noreply, ts, hst}

      {t, rest} ->
        Process.cancel_timer(t.timer)
        attempt(%{t | io: Map.put(t.io, key, result)}, %{ts | parked: rest}, hst, h)
    end
  end

  defp remember(ts, req_id, reply) do
    order = :queue.in(req_id, ts.order)
    ts = %{ts | replies: Map.put(ts.replies, req_id, reply), order: order}

    if map_size(ts.replies) > @cache do
      {{:value, old}, order} = :queue.out(ts.order)
      %{ts | replies: Map.delete(ts.replies, old), order: order}
    else
      ts
    end
  end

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

  # Every tool of a host runs in its one process, so a slow call (or a long wait in its mailbox)
  # delays the others: say so, with the split between waiting and working.
  defp slow_call(frame, queue_ms, run_ms) do
    :telemetry.execute([:polianka, :tool_handler, :call], %{queue_ms: queue_ms, run_ms: run_ms}, %{tool: frame["tool"]})

    if queue_ms + run_ms >= @slow_ms,
      do: Logger.warning("tool handler: slow #{frame["tool"]}: queued #{queue_ms} ms, ran #{run_ms} ms")
  end

  defp run(frame, topic, hst, h) do
    req_id = frame["req_id"]

    with :ok <- check(frame),
         ctx = Map.put(Tools.ctx(frame, topic, h.proj.(hst)), :per_topic, h.per_topic),
         :ok <- if(is_binary(ctx.topic), do: :ok, else: {:error, "#{frame["tool"]}: unknown topic"}),
         {:ok, events, result} <- build_deferred(frame, ctx, h.store.(hst)),
         {:ok, hst} <- append(h, hst, ctx.topic, events, Process.get(:pk_cmd_rows, [])) do
      push_cmds()
      {Polianka.Tools.to_res_frame(req_id, {:ok, result}), hst}
    else
      {:error, msg} -> {Polianka.Tools.to_res_frame(req_id, {:error, to_string(msg)}), hst}
    end
  rescue
    e -> {Polianka.Tools.to_res_frame(frame["req_id"], {:error, "#{frame["tool"]}: #{Exception.message(e)}"}), hst}
  after
    Process.delete(:pk_cmd_rows)
    Process.delete(:pk_cmd_store)
  end

  defp build_deferred(frame, ctx, store) do
    Process.put(:pk_cmd_rows, [])
    # kill switch: `config :polianka, single_commit_cmds: false` restores the separate command commit
    if Polianka.Config.get(:single_commit_cmds), do: Process.put(:pk_cmd_store, store)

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

  # entity rows without events are written alone
  defp append(_h, hst, _topic, [], []), do: {:ok, hst}

  defp append(h, hst, _topic, [], rows) do
    case Polianka.EventStore.entity_put_many(h.store.(hst), rows) do
      :ok -> {:ok, hst}
      {:error, e} -> {:error, "event store: #{inspect(e)}"}
      other -> {:error, "event store: #{inspect(other)}"}
    end
  end

  defp append(h, hst, topic, events, rows), do: h.append.(hst, topic, events, rows)
end
