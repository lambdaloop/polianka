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
        {false, retry(%{st | q: q})}

      true ->
        {false, arm(%{st | q: q})}
    end
  end

  def with_notices(%{notices: n} = st, text) when is_list(n) and n != [],
    do: {%{st | notices: []}, Enum.join(n, "\n") <> "\n" <> text}

  def with_notices(st, text), do: {st, text}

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
        # the command log gave up (dead or expired): the items are pending again and go out once more with a notice line.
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

  defp batch_sent(st, id) do
    cond do
      # the turn failed while this send was still running: it is held like the accepted ones (see turn_failed)
      failed_in_flight?(st, id) -> st |> unsend(id) |> arm()
      Keyword.get(st.o, :confirm_on_send, false) -> elem(confirm_now(st, id), 1)
      true -> accepted(st, id)
    end
  end

  # The items are pending again once; a second failure of the same items ends them dead, so a message the manager
  # cannot take is not sent forever.
  defp batch_failed(st, id, err) do
    {fate, q} = MgrQueue.fail(st.q, id)
    st = save(%{st | q: q})

    case fate do
      :retry -> st |> notice_line("manager message not delivered (#{undelivered_reason(err)}); kept") |> retry()
      :dead -> notice_line(st, "manager message not delivered (#{undelivered_reason(err)}); dropped")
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

  # a batch still being sent when the manager's turn fails: marked, so its send result requeues it held
  def mark_failed_in_flight(st), do: %{st | q: MgrCmd.mark_failed(st.q, st.tasks)}

  def failed_in_flight?(st, id), do: MgrCmd.failed?(st.q, id)

  # the session took batch `id` (queued or started a turn); it waits for the turn that consumes it
  def accepted(st, id), do: save(%{st | q: MgrCmd.accepted(st.q, id, st.seq)})

  def confirm_accepted(st, seq) do
    {done, q} = MgrCmd.confirm_accepted(st.q, seq)
    if done == [], do: st, else: save(%{st | q: q})
  end

  def unsend_accepted(st), do: st.q.inflight |> Enum.filter(& &1["accepted"]) |> Enum.reduce(st, &unsend(&2, &1["id"]))

  def submit_batch(st, id, text) do
    case MgrCmd.submit(
           st.topic,
           st.root_sid,
           id,
           text,
           st.o[:deliver] || {Polianka.Root.Server, :no_deliver, []},
           st.o[:deliver_ms] || 5_000
         ) do
      :ok -> %{st | tasks: Map.put(st.tasks, make_ref(), {nil, {:batch, id}})}
      _ -> st |> notice_line("manager batch #{id} could not be queued; kept") |> unsend(id) |> retry()
    end
  end

  # the sweep hands the open batches to the command queue again: one whose queue died still gets its result
  def resubmit_open(st) do
    MgrCmd.resubmit_open(
      st.q,
      st.topic,
      st.root_sid,
      st.o[:deliver] || {Polianka.Root.Server, :no_deliver, []},
      st.o[:deliver_ms] || 5_000
    )

    st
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

  def retry(st) do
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
