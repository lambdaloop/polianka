defmodule Polianka.Topic.CommandLog do
  @moduledoc """
  The command log of a topic server (§7): commands are recorded as `command.created`, handed to the edge over
  EdgeLink through the topic's Commands.Queue and finished with `command.result`; callers can wait on a command.
  Moved out of Polianka.Topic.Server; every function takes the server's state map.
  """
  require Logger

  alias Polianka.Backoff
  alias Polianka.Commands.{Native, Queue, Retry, Shadow, Tick}
  alias Polianka.Topic.{AnswerEscalation, AnswerSweep, NativeAnswer, Restore, Transcript, Write}

  @doc "`{:command, attrs}` call: record a command and hand it to the edge; replies with the stored command."
  def command(st, attrs) do
    a = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)
    op = a["op"]
    args = a["args"] || %{}
    {q, durable} = command_flags(op, args)

    cond do
      dup = duplicate(st, a) -> {:reply, {:ok, dup}, st}
      st.native == nil and not q -> {:reply, {:error, :offline_node}, st}
      true -> create(st, new_cmd(st, a, op, args, q, durable))
    end
  end

  defp duplicate(st, a) do
    (a["id"] && st.commands[a["id"]]) ||
      (a["idem_key"] && Enum.find_value(st.commands, fn {_, c} -> if same_attempt?(c, a["idem_key"]), do: c end))
  end

  # An idem key stops a double click or a redelivery, not a deliberate repeat: a failed, dead or expired command
  # is retried, and an answer to an ask that finished long ago is sent again (the ask may have been re-opened by
  # a withdraw, and the same pick must reach the agent again).
  @answer_dedupe_s 30
  defp same_attempt?(%{"idem_key" => key} = c, key), do: retriable?(c) == false
  defp same_attempt?(_, _), do: false

  defp retriable?(%{"status" => s}) when s in ["failed", "dead", "expired"], do: true

  defp retriable?(%{"status" => "ok", "idem_key" => "ask:" <> _, "created_at" => at}) do
    case DateTime.from_iso8601(to_string(at)) do
      {:ok, dt, _} -> DateTime.diff(DateTime.utc_now(), dt) > @answer_dedupe_s
      _ -> false
    end
  end

  defp retriable?(_), do: false

  defp new_cmd(st, a, op, args, q, durable) do
    cmd = %{
      "id" => a["id"] || cmd_id(st, a["idem_key"]),
      "op" => op,
      "args" => args,
      "node" => a["node"],
      "actor" => a["actor"],
      "via" => a["via"],
      "idem_key" => a["idem_key"],
      "created_at" => Write.now_iso(),
      "queueable" => q,
      "durable" => durable,
      "expires_at" => expiry(durable),
      "status" => "queued",
      "gen" => nil
    }

    if st.native, do: mark_sent(cmd, nil), else: cmd
  end

  # A command with an idem key gets an id derived from it (and from how many commands already carry that key), so a
  # resend that this server failed to see as a repeat (its fold of the first copy lagged behind a forwarded append)
  # makes the same id: the store keeps one `command.created` and the edge drops the second send by id. Lili's one
  # message was delivered four times on 12-08 when each send timed out on the web side and she sent it again.
  defp cmd_id(st, key) when is_binary(key) and key != "" do
    n = Enum.count(st.commands, fn {_, c} -> c["idem_key"] == key end)
    hash = :crypto.hash(:sha256, "#{st.topic}\n#{key}\n#{n}")
    "c_" <> (hash |> binary_part(0, 8) |> Base.encode16(case: :lower))
  end

  defp cmd_id(_st, _key), do: "c_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  # a non-durable command may wait for an edge for 24 h (`expire_queued/1` enforces it)
  defp expiry(true), do: nil
  defp expiry(_), do: DateTime.utc_now() |> DateTime.add(24 * 3600) |> DateTime.to_iso8601()

  defp create(st, cmd) do
    with {:ok, st, cmd} <- NativeAnswer.native_answer(st, cmd),
         {:ok, st} <- NativeAnswer.keep_if_unrecorded(cmd, record_created(st, cmd)) do
      st = keep_created(st, cmd)
      {audit, st} = {st.audit_next, %{st | audit_next: nil}}
      if audit == nil and st.native, do: send_native(st, cmd)
      st = if audit, do: NativeAnswer.start_audit(st, cmd, audit), else: st
      {:reply, {:ok, cmd}, st}
    else
      # handled entirely by the hub (no edge round trip): recorded as done
      {:done, st, cmd, data} -> done(st, cmd, data)
      {:refused, why, st} -> {:reply, {:error, why}, st}
      {:error, e} -> {:reply, {:error, {:store_unavailable, e}}, st}
    end
  end

  defp done(st, cmd, data) do
    case record_created(st, cmd) do
      {:ok, st} ->
        st = finish(st, cmd, "ok", nil, nil, data)
        {:reply, {:ok, st.commands[cmd["id"]]}, st}

      {:error, e} ->
        {:reply, {:error, {:store_unavailable, e}}, st}
    end
  end

  @doc """
  `{:retry_command, id}` call: send a failed, dead or expired command again under the same id. It is recorded as a
  new `command.created` with attempt + 1, so the log, the bubble and the commands row start over; any other state
  answers with the command as it is, which makes a double click harmless. `retried_at` restarts the queue's deadline
  clock (the original `created_at` stays), so a command that expired for age gets a full attempt window again.
  """
  def retry(st, id) do
    case Map.fetch(st.commands, id) do
      :error ->
        {:reply, {:error, :not_found}, st}

      {:ok, %{"status" => s} = c} when s in ["failed", "dead", "expired"] ->
        if st.native, do: retry_native(st, c), else: {:reply, {:error, :offline_node}, st}

      {:ok, c} ->
        {:reply, {:ok, c}, st}
    end
  end

  defp retry_native(st, c) do
    again =
      c
      |> Map.drop(["error", "detail", "data", "done_at", "delivered"])
      |> Map.put("attempt", Shadow.attempt(c) + 1)
      |> Map.put("retried_at", Write.now_iso())
      |> Map.put("expires_at", expiry(c["durable"] == true))
      |> mark_sent(nil)

    case record_created(st, again) do
      {:ok, st} ->
        send_native(st, again)
        {:reply, {:ok, st.commands[c["id"]]}, st}

      {:error, e} ->
        {:reply, {:error, {:store_unavailable, e}}, st}
    end
  end

  @doc "`{:get_command, id}` call."
  def get(st, id), do: {:reply, Map.fetch(st.commands, id) |> ok_or(:not_found), st}

  @doc "`{:await_command, id, timeout}` call: answer now when the command is done, else park the caller."
  def await(st, id, timeout, from) do
    case Map.fetch(st.commands, id) do
      :error ->
        {:reply, {:error, :not_found}, st}

      {:ok, %{"status" => s} = c} when s in ["ok", "failed", "dead", "expired"] ->
        {:reply, {:ok, c}, st}

      {:ok, _} ->
        ref = make_ref()
        Process.send_after(self(), {:await_timeout, id, ref}, timeout)
        {:noreply, %{st | waiters: Map.update(st.waiters, id, [{from, ref}], &[{from, ref} | &1])}}
    end
  end

  @doc "`{:cmd_result, pid, f}` cast: the edge's answer for a command that was sent."
  def on_result(st, pid, f) do
    case {is_nil(pid) and not is_nil(st.native), Map.fetch(st.commands, f["id"])} do
      {true, {:ok, %{"status" => "sent"} = c}} ->
        {status, err} = outcome(f)

        case put_pull_result(st, c, f) do
          :ok ->
            {:noreply, finish(st, with_timing(c, f), status, err, f["detail"], f["data"])}

          e ->
            Logger.error("topic #{st.topic}: transcript pull not stored: #{inspect(e)}")
            {:noreply, finish(st, with_timing(c, f), "failed", "store_unavailable", nil, nil)}
        end

      _ ->
        {:noreply, st}
    end
  end

  # the queue's timing for the send (its stamps, attempts and the command it waited behind) is kept on the result
  defp with_timing(c, %{"timing" => t}) when is_map(t), do: Map.put(c, "timing", t)
  defp with_timing(c, _), do: c

  # "dead" and "expired" are the queue giving up (no more attempts, deadline passed), "failed" is the host refusing
  defp outcome(%{"ok" => true}), do: {"ok", nil}
  defp outcome(%{"final" => final} = f) when final in ["dead", "expired"], do: {final, f["error"] || final}
  defp outcome(f), do: {"failed", f["error"] || "refused"}

  defp put_pull_result(st, %{"op" => "transcript_pull", "node" => node, "args" => args}, %{
         "ok" => true,
         "data" => %{"entries" => entries}
       })
       when is_list(entries) do
    since = if args["entry"], do: nil, else: args["since"] || :start
    put_transcript(st, node, entries, since)
  end

  defp put_pull_result(_, _, _), do: :ok

  defp put_transcript(st, node, entries, since) do
    Restore.safe(fn -> Transcript.put(st.store, st.store_name, st.topic, node, entries, since) end)
  end

  @doc false
  def await_timeout(st, id, ref) do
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

  defp mark_sent(c, gen), do: Map.merge(c, %{"status" => "sent", "gen" => gen, "sent_at" => Write.now_iso()})

  # Native topics (§7): the command goes to the Elixir edge over EdgeLink. Core.command is durable and async;
  # the topic's Commands.Queue sends and retries it, the answer comes back as the :cmd_result cast.
  def send_native(st, c, extra \\ %{}) do
    edge = st.native
    sender = Polianka.Config.get(:test_native_command_sender) || (&Native.command/3)

    frame = %{
      "op" => c["op"],
      "node" => c["node"],
      "topic" => st.topic,
      "args" => c["args"],
      "actor" => c["actor"],
      "cmd_id" => c["id"]
    }

    # a native rewrite (request_review -> spawn) carries extra top-level edge fields in "wire"
    frame = if is_map(c["wire"]), do: Map.merge(frame, c["wire"]), else: frame
    # the edge and core dedupe by this key, so every attempt of a retried command needs its own
    key = if Shadow.attempt(c) > 1, do: "#{c["id"]}~#{Shadow.attempt(c)}", else: c["id"]
    send = fn -> sender.(edge, key, frame) end
    me = self()
    # wall-clock stamp of the topic's submit, so the queue's timing lines up with the store's timestamps
    item = %{id: c["id"], cmd: c, frame: frame, send: send, reply_to: me, submitted_ms: System.os_time(:millisecond)}

    case Queue.submit(st.topic, item |> Map.merge(queue_opts(c)) |> Map.merge(extra)) do
      :ok ->
        :ok

      other ->
        GenServer.cast(
          me,
          {:cmd_result, nil, %{"id" => c["id"], "ok" => false, "error" => "no command queue: #{inspect(other)}"}}
        )
    end
  end

  # an answer to an ask card, and the notice that it did not arrive, is held through noproc (the session node down or
  # relaunching) until the 24 h message deadline, not dropped after five attempts: the asking session must hear it
  @answer_attempt_ms 90_000

  @doc false
  def queue_opts(c) do
    if NativeAnswer.answer?(c) or NativeAnswer.notice?(c),
      do: %{
        patient: true,
        deadline_ms: Retry.deadline_ms("message"),
        attempt_ms: @answer_attempt_ms,
        lane: {:cmd, c["id"]}
      },
      else: %{}
  end

  # after a restart (and on every parity tick) the open native commands are handed to the queue again. A queueable
  # command made while the topic had no edge waits as "queued": it goes out once an edge is there.
  def resume_open(st) do
    st = st |> expire_queued() |> stall_sweep()
    if st.native, do: send_open(st), else: st
  end

  # an answer still waiting past the stall mark with no receipt is flagged once (AnswerSweep), so it shows as waiting
  defp stall_sweep(st) do
    now = System.system_time(:millisecond)

    Enum.reduce(AnswerSweep.stalled(st.commands, now), st, fn {c, waited}, st ->
      st |> NativeAnswer.stalled(c, waited) |> put_cmd(Map.put(c, "stalled", true))
    end)
    |> redrive_sweep(now)
  end

  # an answer still waiting after the stall mark goes out again, whatever the queue still holds for it (a hung send,
  # a blocked lane); the command id is the same, so the edge dedupes. The first few are logged as events.
  defp redrive_sweep(st, now) do
    if st.native do
      Enum.reduce(AnswerSweep.redrive_due(st.commands, now), st, fn {c, waited}, st ->
        n = (c["redrives"] || 0) + 1
        c = Map.merge(c, %{"redrives" => n, "redriven_ms" => now})
        st = if n <= 3, do: NativeAnswer.redriven(st, c, waited, n), else: st
        # still no receipt after the second redrive: the answer's text goes to the session by its own node
        st = if AnswerEscalation.due?(n), do: AnswerEscalation.escalate(st, c, waited), else: st
        send_native(st, c, %{redrive: true})
        put_cmd(st, c)
      end)
    else
      st
    end
  end

  # a command that waited past its `expires_at` for an edge ends "expired" (a command.result, which the projection
  # reads as the bubble's expired state); a sent one is the queue's, which expires it by its own deadline
  defp expire_queued(st) do
    now = DateTime.utc_now()

    Enum.reduce(st.commands, st, fn
      {_, %{"status" => "queued", "expires_at" => exp} = c}, st when is_binary(exp) ->
        case DateTime.from_iso8601(exp) do
          {:ok, t, _} ->
            if DateTime.compare(t, now) == :lt,
              do: finish(st, c, "expired", "expired before an edge took it", nil, nil),
              else: st

          _ ->
            st
        end

      _, st ->
        st
    end)
  end

  defp send_open(st) do
    Enum.reduce(st.commands, st, fn
      {_, %{"status" => "queued"} = c}, st ->
        sent = mark_sent(c, c["gen"])
        send_native(st, sent)
        put_cmd(st, sent)

      {_, %{"status" => "sent"} = c}, st ->
        send_native(st, c)
        st

      _, st ->
        st
    end)
  end

  # the append folds the command, but a forwarded append can return before the hub's replica holds it (the fold then
  # reads a range without it): keep it anyway, so the next send with the same idem key is answered as a repeat
  defp keep_created(st, c), do: if(Map.has_key?(st.commands, c["id"]), do: st, else: put_cmd(st, c))

  defp put_cmd(st, c), do: %{st | commands: Map.put(st.commands, c["id"], c)}

  # the command log: created is appended before the command goes anywhere, so a command that exists is on disk
  defp record_created(st, c) do
    Tick.arm()

    case Write.do_append(st, [
           Write.build(
             st,
             %{id: created_event_id(c), type: "command.created", node: c["node"], payload: Shadow.created(c)},
             "hub"
           )
         ]) do
      {:ok, _, st} -> {:ok, st}
      {:error, e, _st} -> {:error, e}
    end
  end

  # one event id per command attempt: appending the same attempt again (a resend after a timed out append) is
  # deduped by the store instead of stored twice
  defp created_event_id(c), do: "e_" <> c["id"] <> "_" <> Integer.to_string(Shadow.attempt(c))

  defp finish(st, c, status, err, detail, data) do
    done =
      Map.merge(c, %{
        "status" => status,
        "error" => err,
        "detail" => detail,
        "data" => data,
        "done_at" => Write.now_iso()
      })

    st = finish_persist(st, done)

    cond do
      # an answer the queue gave up on: the session never got its text, so the log says so and the session is told
      status in ["dead", "expired"] and NativeAnswer.answer?(done) ->
        st |> NativeAnswer.undelivered(done, status) |> notify_asker(done, status)

      # an answer the edge took: its receipt, so the card and the log show it arrived
      status == "ok" and NativeAnswer.answer?(done) ->
        NativeAnswer.delivered(st, done)

      true ->
        st
    end
  end

  # the asking session hears that its answer did not reach the topic: a follow-up held through noproc (queue_opts)
  defp notify_asker(st, c, status) do
    ask = get_in(c, ["args", "ask"])
    option = get_in(c, ["args", "option"])
    args = %{"rpc" => %{"type" => "follow_up", "message" => NativeAnswer.notice_text(ask, option, status)}}
    {q, durable} = command_flags("rpc", args)
    a = %{"op" => "rpc", "node" => c["node"], "actor" => "hub", "idem_key" => NativeAnswer.notice_key(ask)}
    {:reply, _, st} = create(st, new_cmd(st, a, "rpc", args, q, durable))
    st
  end

  defp cmd_result(done),
    do: Phoenix.PubSub.broadcast(Polianka.PubSub, "cmd:" <> done["id"], {:command_result, done["id"], done})

  # A failed append is retried with a growing delay (1 s, 2 s, 4 s ... 30 s): a full disk is not hammered once a second
  # forever, and the log says so once per step. `attempt` rides on the retry message, no state field.
  @persist_retry_base_ms 1_000
  @persist_retry_cap_ms 30_000

  def finish_persist(st, done, attempt \\ 1) do
    ev = Write.build(st, %{type: "command.result", node: done["node"], payload: Shadow.result(done)}, "hub")

    case Write.do_append(st, [ev]) do
      {:ok, _, st} ->
        {ws, waiters} = Map.pop(st.waiters, done["id"], [])
        Enum.each(ws, fn {from, _} -> GenServer.reply(from, {:ok, done}) end)
        if Process.whereis(Polianka.PubSub), do: cmd_result(done)
        %{put_cmd(st, done) | waiters: waiters}

      {:error, e, st} ->
        {ms, escalated?} = Backoff.step(attempt, @persist_retry_base_ms, @persist_retry_cap_ms)

        if escalated?,
          do:
            Logger.error(
              "topic #{st.topic}: command result persistence failed (attempt #{attempt}, retry in #{ms} ms): #{inspect(e)}"
            )

        Process.send_after(self(), {:persist_finished, done, attempt + 1}, ms)
        put_cmd(st, %{done | "status" => "persisting"})
    end
  end

  # `topic`: a topic a node owns is online while its node's link is up, whatever edge it names
  def native_up?(edge, topic \\ nil)
  def native_up?(nil, nil), do: false

  def native_up?(edge, topic) do
    case Polianka.TopicLink.Owner.lookup(topic || "") do
      %{kind: :topic_node, link: link} -> link == :up
      _ -> edge_up?(edge)
    end
  catch
    _, _ -> false
  end

  defp edge_up?(nil), do: false

  defp edge_up?(edge) do
    case Polianka.EdgeLink.Hub.edges() do
      %{^edge => %{up: true}} -> true
      _ -> false
    end
  end
end
