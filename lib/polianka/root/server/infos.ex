defmodule Polianka.Root.Server.Infos do
  @moduledoc false

  require Logger
  import Polianka.Root.Server.Base
  alias Polianka.Root.Obligations
  alias Polianka.Root.Timed
  alias Polianka.Wake.AutoResume
  alias Polianka.Root.Server.{EventFold, Outbox, Sweeps}
  alias Polianka.Root.Server.State

  def handle({:late_done, ids}, st), do: on_late_done(ids, st)

  def handle({:late_deliver, sid, text}, st),
    do: {:noreply, Outbox.deliver_async(st, {:late, sid}, sid, text, "follow_up")}

  def handle(:flush, st), do: on_flush(st)
  def handle({:stale_ctx, ctx}, st), do: {:noreply, Sweeps.stale_decide(st, ctx)}
  def handle(:sweep, st), do: {:noreply, Timed.call(:sweep, fn -> Sweeps.sweep(st) end)}
  def handle({ref, res}, st) when is_reference(ref) and is_map_key(st.tasks, ref), do: on_task_done(ref, res, st)
  def handle({:DOWN, ref, :process, _, reason}, st) when is_map_key(st.tasks, ref), do: on_task_down(ref, reason, st)
  def handle({:DOWN, ref, :process, _, reason}, %State{sub_ref: ref} = st), do: on_sub_down(reason, st)
  def handle(:auto_resume, st), do: on_auto_resume(st)
  def handle(:resubscribe, st), do: {:noreply, Outbox.subscribe(st)}
  def handle({:session_event, sid, %{"ev" => "turn_done"} = ev}, %State{root_sid: sid} = st), do: on_turn_done(ev, st)
  def handle({:session_event, sid, %{"ev" => "turn_failed"}}, %State{root_sid: sid} = st), do: on_turn_failed(st)

  def handle({:session_event, sid, %{"ev" => "session_errored"}}, %State{root_sid: sid} = st),
    do: on_session_errored(st)

  def handle({:appended, topic, evs}, %State{topic: topic} = st), do: on_appended(evs, st)
  def handle({:appended, _, _}, st), do: {:noreply, st}
  # a timer armed before jcode → pi export was removed
  def handle(:pi_export, st), do: {:noreply, Map.put(st, :export_t, nil)}
  def handle({:idle_at, seq, true}, st), do: {:noreply, Outbox.confirm_accepted(st, seq)}
  def handle({:task_timeout, ref}, st) when is_map_key(st.tasks, ref), do: on_task_timeout(ref, st)
  def handle({:audit_deferred, sid}, st), do: on_audit_deferred(sid, st)
  # trapping must not change who can kill us: a linked process exiting :normal is ignored (as without
  # trap_exit), any other exit reason stops us, now through terminate/2
  def handle({:EXIT, _pid, :normal}, st), do: {:noreply, st}
  def handle({:EXIT, _pid, reason}, st), do: {:stop, reason, st}
  def handle(_m, st), do: {:noreply, st}

  def on_late_done(ids, st),
    do: {:noreply, Map.put(st, :late_done, Enum.into(ids, Map.get(st, :late_done) || MapSet.new()))}

  def on_flush(st) do
    {_, st} = Outbox.do_flush(%{st | flush_t: nil}, false)
    {:noreply, st}
  end

  # a delivery task finished
  def on_task_done(ref, res, st) do
    Process.demonitor(ref, [:flush])
    {:noreply, Outbox.done(st, ref, res)}
  end

  def on_task_down(ref, reason, st),
    do: {:noreply, Outbox.done(st, ref, {:error, {:down, reason}})}

  # the manager session process died: what it accepted but had not consumed is lost with it
  def on_sub_down(reason, st) do
    # D3: what the session accepted is in its persisted queue (or already in jcode's history); sending it
    # again made the manager see each batch twice. It stays in flight until a turn settles it.
    Logger.warning(
      "root #{st.topic}: manager session down (#{inspect(reason, limit: 5)}); accepted messages stay with its saved queue"
    )

    Process.send_after(self(), :resubscribe, st.o[:retry_ms] || Polianka.Config.get(:root_retry_ms))
    {:noreply, %{st | sub: nil, sub_ref: nil} |> Outbox.retry()}
  end

  def on_auto_resume(st) do
    {due, res} = AutoResume.take_due(st.resume, now(st))
    st = %{st | resume: res, resume_t: nil}
    ok? = st.o[:resume_ok] || fn _sid -> true end

    st =
      Enum.reduce(due, st, fn {sid, s}, acc ->
        if safe(fn -> ok?.(sid) end) == false do
          Logger.info("root #{acc.topic}: auto-resume of #{sid} skipped (moved on)")
          acc
        else
          Logger.info("root #{acc.topic}: auto-resume #{s["attempt"]} of #{sid} after #{s["label"]}")
          Outbox.resume_one(acc, sid, s)
        end
      end)

    {:noreply, st |> save() |> Outbox.arm_resume()}
  end

  # TS message_end for the wake (root.ts: mq_batch confirm). jcode has no per-message consume event; a turn
  # ends and the session is idle (no queued follow-up) => everything it accepted before was consumed.
  def on_turn_done(ev, st) do
    # an errored turn keeps a hold (the auto-resume releases it); a good one settles it
    st = %{st | seq: st.seq + 1}
    st = if get_in(ev, ["turn", "outcome"]) == "errored", do: st, else: Outbox.release(st)
    st = Outbox.arm(st)
    seq = st.seq
    me = self()

    case st.o[:idle] do
      nil ->
        {:noreply, Outbox.confirm_accepted(st, seq)}

      f ->
        run_task(fn -> send(me, {:idle_at, seq, safe(fn -> cb(f, []) end) == true}) end)
        {:noreply, st}
    end
  end

  # a failed manager turn: what it accepted goes back to the queue, but is HELD (not re-sent at once).
  # It leaves with the auto-resume (one turn: the resume line plus the batch), with the next turn
  # anything else starts, or when the manager settles. Re-sending at once doubled the manager's
  # turns and, on a persistent error, looped every retry_ms past the auto-resume backoff.
  def on_turn_failed(st),
    do:
      {:noreply,
       st |> Outbox.unsend_accepted() |> Outbox.mark_failed_in_flight() |> Outbox.hold() |> save() |> Outbox.arm()}

  def on_session_errored(st),
    do: {:noreply, st |> Outbox.unsend_accepted() |> Outbox.retry()}

  # obligations from the topic's committed events (TS root.ts writers): messages owed an answer,
  # answers sent, waiting_on, sessions that ended
  def on_appended(evs, st) do
    evs = Polianka.Boundary.Event.parse_events(evs)
    obl = EventFold.obl_from_events(st.obl || Obligations.new(), st.root_sid, evs, now(st))
    old = Map.get(st, :ledger) || []
    ledger = EventFold.ledger_from_events(old, evs)
    st2 = %{st | obl: obl} |> Map.put(:ledger, ledger) |> EventFold.notify_overrides(old, evs)
    {:noreply, if(obl == st.obl and ledger == old, do: st, else: save(st2))}
  end

  def on_task_timeout(ref, st) do
    {pid, _} = st.tasks[ref]
    Task.Supervisor.terminate_child(Polianka.Tasks, pid)
    Process.demonitor(ref, [:flush])
    {:noreply, Outbox.done(st, ref, {:error, :timeout})}
  end

  def on_audit_deferred(sid, st) do
    st = Map.put(st, :audit_t, nil)
    {:noreply, if(is_map(st.o[:audit]), do: Sweeps.audit_now(st, sid, st.o[:audit], now(st)), else: st)}
  end
end
