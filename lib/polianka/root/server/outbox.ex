defmodule Polianka.Root.Server.Outbox do
  @moduledoc false

  require Logger
  import Polianka.Root.Server.Base
  alias Polianka.Root.MgrCmd
  alias Polianka.Root.MgrQueue
  alias Polianka.Root.Wakes
  alias Polianka.Wake.AutoResume
  alias Polianka.Root.Server.State

  def confirm_now(st, id) do
    {ch, q} = MgrQueue.confirm(st.q, id)
    {ch, save(%{st | q: q})}
  end

  def finish_cmd(st, {ref, res}), do: done(st, ref, res)
  def finish_cmd(st, nil), do: st

  def do_flush(st, force) do
    if held?(st) and not force, do: {false, st}, else: flush_now(st, force)
  end

  def flush_now(st, force) do
    ready = ready?(st)
    me = self()
    {sent, q} = MgrQueue.flush(st.q, now: now(st), ready: ready, force: force, send: &send(me, {:batch_out, &1}))

    cond do
      sent ->
        st = save(%{st | q: q})

        receive do
          {:batch_out, b} ->
            {st, text} = with_notices(st, MgrQueue.digest_text(b["items"]) <> "\n[mq_batch #{b["id"]}]")
            # the exact text (notice lines included) is kept with the batch, so a restart resubmits the same message
            {true, submit_batch(save(%{st | q: MgrCmd.remember_text(st.q, b["id"], text)}), b["id"], text)}
        after
          0 -> {true, st}
        end

      st.q.pending != [] and not ready ->
        {false, poll(%{st | q: q})}

      true ->
        {false, arm(%{st | q: q})}
    end
  end

  def with_notices(%{notices: n} = st, text) when is_list(n) and n != [],
    do: {%{st | notices: []}, Enum.map_join(n, "\n", &notice_text/1) <> "\n" <> text}

  def with_notices(st, text), do: {st, text}

  defp notice_text({_subject, line}), do: line
  defp notice_text(line), do: line

  def deliver_async(st, what, sid, text, how) do
    f = st.o[:deliver] || {Polianka.Root.Server, :no_deliver, []}
    t = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> cb(f, [sid, text, how]) end)
    Process.send_after(self(), {:task_timeout, t.ref}, st.o[:deliver_ms] || 5_000)
    %{st | tasks: Map.put(st.tasks, t.ref, {t.pid, what})}
  end

  def done(st, ref, res) do
    {{_pid, what}, tasks} = Map.pop(st.tasks, ref)
    st = %{st | tasks: tasks}

    case {what, res} do
      {{:batch, id}, ok} when ok in [:ok, {:ok}] or (is_tuple(ok) and elem(ok, 0) == :ok) ->
        batch_sent(st, id)

      {{:batch, id}, err} ->
        # the command log gave up (dead or expired): the items are pending again, once, with a notice line.
        # The reason is cut short: it quotes the message it failed to send, which carried the previous notice, so
        # every retry nested the last one and the line grew without bound.
        batch_failed(st, id, err)

      {{:resume, sid}, r} ->
        failed_notice(st, r, "auto-resume of #{sid} not delivered")

      {{:answer, ask}, r} ->
        failed_notice(st, r, "answer #{ask} not delivered")

      # R22 late-conversion notice (was unmatched: every one crashed the root server)
      {{:late, sid}, r} ->
        failed_notice(st, r, "away-assumption notice to #{sid} not delivered")

      {other, r} ->
        Logger.warning("root #{st.topic}: task #{inspect(other)} finished: #{inspect(r, limit: 5)}")
        st
    end
  end

  defp failed_notice(st, :ok, _), do: st
  defp failed_notice(st, {:ok, _}, _), do: st
  defp failed_notice(st, r, what), do: notice_line(st, "#{what}: #{inspect(r, limit: 5)}")

  # the command log delivered the batch: it ends here. The manager's own turn is not tracked; a message it took
  # is in its session queue or history, and the command log owns every retry before that.
  defp batch_sent(st, id), do: elem(confirm_now(st, id), 1)

  # The items are pending again once; a second failure of the same items ends them dead, so a message the manager
  # cannot take is not sent forever.
  defp batch_failed(st, id, err) do
    {fate, q} = MgrQueue.fail(st.q, id)
    st = save(%{st | q: q})

    case fate do
      :retry ->
        st |> notice_line("manager message not delivered (#{undelivered_reason(err)}); kept", "undelivered") |> arm()

      :dead ->
        notice_line(st, "manager message not delivered (#{undelivered_reason(err)}); dropped", "undelivered")
    end
  end

  def unsend(st, id) do
    {_, q} = MgrQueue.unsend(st.q, id)
    save(%{st | q: q})
  end

  @doc false
  # the cause of a failed send in one short line: the text before the quoted message, without the message itself
  def undelivered_reason(err) do
    s = if is_binary(err), do: err, else: inspect(err, limit: 5, printable_limit: 200)
    s = s |> String.split("{:send_message", parts: 2) |> hd() |> String.split("[polianka]", parts: 2) |> hd()
    s = String.trim_trailing(s, ", ")
    if String.length(s) > 160, do: String.slice(s, 0, 159) <> "…", else: s
  end

  def submit_batch(st, id, text) do
    case MgrCmd.submit(
           st.topic,
           st.root_sid,
           id,
           text,
           st.o[:deliver] || {Polianka.Root.Server, :no_deliver, []},
           attempt_ms: st.o[:deliver_ms] || 5_000
         ) do
      :ok -> %{st | tasks: Map.put(st.tasks, make_ref(), {nil, {:batch, id}})}
      _ -> st |> notice_line("manager batch #{id} could not be queued; kept") |> unsend(id) |> poll()
    end
  end

  # the sweep hands the open batches to the command queue again: one whose queue died still gets its result
  # Each hand-over is a call into the topic's command queue (up to 5 s), so it runs in a task, never in the
  # server loop, and one at a time: a sweep that finds one still out leaves it alone (a task that never reports
  # back is given up on after @resubmit_ms). The queue's answers go to this server, not to the task.
  @resubmit_ms 30_000

  def resubmit_open(%{q: %{inflight: [_ | _]}} = st) do
    if resubmit_running?() do
      st
    else
      Process.put(:resubmit_running, System.monotonic_time(:millisecond) + @resubmit_ms)
      {me, q, topic, sid} = {self(), st.q, st.topic, st.root_sid}
      deliver = st.o[:deliver] || {Polianka.Root.Server, :no_deliver, []}
      attempt_ms = st.o[:deliver_ms] || 5_000

      run_task(fn ->
        try do
          MgrCmd.resubmit_open(q, topic, sid, deliver, attempt_ms, me)
        after
          send(me, :resubmit_finished)
        end
      end)

      st
    end
  end

  def resubmit_open(st), do: st

  defp resubmit_running? do
    case Process.get(:resubmit_running) do
      nil -> false
      until -> System.monotonic_time(:millisecond) < until
    end
  end

  def subscribe(%State{sub: nil, root_sid: sid} = st) when is_binary(sid) do
    with f when is_function(f, 1) or is_tuple(f) <- st.o[:subscribe],
         {:ok, pid} when is_pid(pid) <-
           (try do
              cb(f, [sid])
            catch
              _, _ -> nil
            end) do
      %{st | sub: pid, sub_ref: Process.monitor(pid)}
    else
      _ -> st
    end
  end

  def subscribe(st), do: st

  def arm(st) do
    if st.flush_t, do: Process.cancel_timer(st.flush_t)

    case MgrQueue.next_due(st.q, now(st)) do
      nil -> %{st | flush_t: nil}
      due -> %{st | flush_t: Process.send_after(self(), :flush, max(0, due - now(st)))}
    end
  end

  # the manager is not ready (or the queue is down): look again after retry_ms
  def poll(st) do
    if st.flush_t, do: Process.cancel_timer(st.flush_t)
    %{st | flush_t: Process.send_after(self(), :flush, st.o[:retry_ms] || Polianka.Config.get(:root_retry_ms))}
  end

  # enqueue a wake item (and count it), or drop `drop_key` (keep-last: a later quiet report ends the need)
  def queue(st, nil, key, drop?) do
    if drop? and key, do: %{st | q: elem(MgrQueue.drop(st.q, key), 1)}, else: st
  end

  def queue(st, it, _key, _drop?) do
    if it["needs"] do
      {n, log, recs} = Wakes.record(st.wakes, it["kind"], it["key"], now(st))
      if n > Wakes.budget(), do: Logger.warning(log), else: Logger.info(log)
      arm(%{st | wakes: recs, q: MgrQueue.add(st.q, it)})
    else
      arm(%{st | q: MgrQueue.add(st.q, it)})
    end
  end

  def resume_cfg(st), do: AutoResume.config(st.o[:auto_resume] || %{})

  def arm_resume(st) do
    if st.resume_t, do: Process.cancel_timer(st.resume_t)

    case AutoResume.next_due(st.resume) do
      nil -> %{st | resume_t: nil}
      due -> %{st | resume_t: Process.send_after(self(), :auto_resume, max(0, due - now(st)))}
    end
  end

  def schedule_sweep(st) do
    Process.send_after(self(), :sweep, st.o[:sweep_ms] || 60_000)
    st
  end

  def ready?(st), do: (f = st.o[:ready]) == nil or safe(f) == true

  # the manager resumes through its queue, so held (and new) items ride in the same turn
  def resume_one(st, sid, s) when sid == st.root_sid do
    it = %{
      "key" => "resume:#{sid}",
      "kind" => "line",
      "needs" => false,
      "at" => Polianka.Root.Text.iso(now(st)),
      "line" => AutoResume.text(s["label"]),
      "item" => %{}
    }

    {_, st} = %{st | q: MgrQueue.add(st.q, it)} |> release() |> do_flush(true)
    st
  end

  def resume_one(st, sid, s), do: deliver_async(st, {:resume, sid}, sid, AutoResume.text(s["label"]), "follow_up")

  # the hold lives in the persisted resume map (hot-load safe: no new struct field)
  @hold "#hold"
  # the hold expires (hold_ms, default 2 min) so a turn that fails for good still gets its batch, once
  def hold(st) do
    ms = st.o[:hold_ms] || 120_000
    Process.send_after(self(), :flush, ms + 5)
    %{st | resume: Map.put(st.resume, @hold, %{"hold" => true, "until" => now(st) + ms})}
  end

  def release(st), do: %{st | resume: Map.delete(st.resume, @hold)}

  @doc false
  def held?(st) do
    case (st.resume || %{})[@hold] do
      %{"until" => u} when is_integer(u) -> u > now(st)
      nil -> false
      _ -> true
    end
  end
end
