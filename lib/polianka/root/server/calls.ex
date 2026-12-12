defmodule Polianka.Root.Server.Calls do
  @moduledoc false

  require Logger
  import Polianka.Root.Server.Base
  alias Polianka.Persist.Latest
  alias Polianka.Root.AskRouting
  alias Polianka.Root.MgrQueue
  alias Polianka.Root.Obligations
  alias Polianka.Root.Server.{Outbox, Recovery, Sweeps}
  alias Polianka.Root.Text
  alias Polianka.Root.Timed
  alias Polianka.Root.Wakes
  alias Polianka.Wake.AutoResume
  alias Polianka.Wake.Items

  # Per-session turn records and re-surfaced proposal keys live in the persisted server state:
  # both are bounded so a long-running root does not grow them without limit
  @max_runs 500
  @surfaced_ttl_ms 30 * 86_400_000

  @doc false
  def prune_runs(runs, cap \\ @max_runs) when is_map(runs) do
    if map_size(runs) <= cap do
      runs
    else
      keep = runs |> Enum.sort_by(fn {_sid, {at, _}} -> at end, :desc) |> Enum.take(cap)
      Map.new(keep)
    end
  end

  @doc false
  def prune_surfaced(seen, now_ms, ttl \\ @surfaced_ttl_ms) when is_map(seen) do
    Map.reject(seen, fn {_key, at} ->
      case Text.parse_iso_ms(at) do
        ms when is_integer(ms) -> now_ms - ms > ttl
        _ -> false
      end
    end)
  end

  def handle({:enqueue, it}, _from, st), do: on_enqueue(it, st)
  def handle({:turn_ended, sid, t}, _from, st), do: on_turn_ended(sid, t, st)
  def handle({:turn_started, sid}, _from, st), do: {:reply, :ok, turn_started(sid, st)}
  def handle({:report, r}, _from, st), do: on_report(r, st)
  def handle({:surfaced, key, line}, _from, st), do: on_surfaced(key, line, st)
  def handle({:audit_swap, cur}, _from, st), do: on_audit_swap(cur, st)
  def handle({:obl, op, args}, _from, st), do: on_obl(op, args, st)
  def handle({:action, a}, _from, st), do: on_action(a, st)
  def handle({:line, key, text, needs}, _from, st), do: on_line(key, text, needs, st)
  def handle({:notice, text}, _from, st), do: {:reply, :ok, notice_line(st, text)}
  def handle({:drop, key}, _from, st), do: on_drop(key, st)
  def handle({:confirm, id}, _from, st), do: on_confirm(id, st)
  def handle({:flush, force}, _from, st), do: on_flush(force, st)
  def handle({:wake, source, detail}, _from, st), do: on_wake(source, detail, st)
  def handle({:obligations, fun}, _from, st), do: on_obligations(fun, st)
  def handle({:ledger, lines}, _from, st), do: on_ledger(lines, st)
  def handle({:view, m}, _from, st), do: on_view(m, st)

  def handle({:root_view, children}, from, st),
    do:
      (
        Timed.view_async(from, fn -> Recovery.view(st, children) end, &run_task/1)
        {:noreply, st}
      )

  def handle({:answer, ask, text, ans, ctx}, _from, st), do: on_answer(ask, text, ans, ctx, st)
  def handle(:state, _from, st), do: on_state(st)
  def handle(:persist, _from, st), do: on_persist(st)

  def turn_started(sid, st) do
    st = %{st | resume: AutoResume.started(st.resume, sid)}
    st = Map.put(st, :runs, prune_runs(Map.put(Map.get(st, :runs) || %{}, sid, {now(st), false})))
    st = if sid == st.root_sid, do: Outbox.release(%{st | obl: Obligations.ack_manager(st.obl, now(st))}), else: st

    st =
      if sid == st.root_sid and not Map.has_key?(st.timings, "manager_ready"), do: phase(st, "manager_ready"), else: st

    st |> save() |> Outbox.arm_resume() |> Outbox.arm()
  end

  def on_enqueue(it, st) do
    it = Map.put_new_lazy(it, "at", fn -> Polianka.Root.Text.iso(now(st)) end)
    st = %{st | q: MgrQueue.add(st.q, it)} |> save()
    {:reply, :ok, Outbox.arm(st)}
  end

  def on_turn_ended(sid, t, st) do
    t = Map.new(t, fn {k, v} -> {to_string(k), v} end)
    n = now(st)

    {plan, res} =
      case t["outcome"] do
        "errored" ->
          AutoResume.failed(
            st.resume,
            sid,
            Polianka.EdgeLink.Native.classify_error(t["error"] || "error"),
            n,
            Outbox.resume_cfg(st)
          )

        _ ->
          {nil, AutoResume.ok(st.resume, sid)}
      end

    if plan && plan["in_s"],
      do:
        Logger.info(
          "root #{st.topic}: #{sid} turn failed (#{t["error"]}); auto-resume #{plan["attempts"] + 1} in #{AutoResume.in_text(plan["in_s"])}"
        )

    st =
      %{st | resume: res}
      |> Sweeps.audit(sid, t["unsandboxed"] == true)
      |> Sweeps.nudge(sid, t["outcome"])
      |> Sweeps.prose_nudge(sid, t)

    # G45/C28: the host's post-turn hook (reviewer settling); never blocks the root
    if f = st.o[:after_turn], do: run_task(fn -> cb(f, [sid, t]) end)
    it = if sid != st.root_sid, do: Items.turn_end(sid, t, plan, n)
    st = if sid != st.root_sid, do: Outbox.queue(st, it, "report:#{sid}", false), else: st
    st = if it && it["needs"], do: %{st | obl: Obligations.note_needs(st.obl, it["item"], n)}, else: st
    {:reply, plan, st |> save() |> Outbox.arm_resume()}
  end

  def on_report(r, st) do
    r = Map.new(r, fn {k, v} -> {to_string(k), v} end)
    # a quiet (done/fyi) report stays a card in the manager's next wake batch (fyi: true); needs wakes it
    {:reply, :ok,
     st
     |> Outbox.queue(Items.report(r, now(st), fyi: r["fyi"] == true), "report:#{r["session"]}", true)
     |> Sweeps.note_report(r)
     |> save()}
  end

  # a stuck proposal the sweep task found: queued for the manager once per key
  def on_surfaced(key, line, st) do
    seen = prune_surfaced((st.obl || %{})["surfaced"] || %{}, now(st))

    if Map.has_key?(seen, key) do
      {:reply, false, st}
    else
      it = %{
        "key" => key,
        "kind" => "line",
        "needs" => true,
        "at" => Polianka.Root.Text.iso(now(st)),
        "line" => line,
        "item" => %{}
      }

      st = %{st | obl: Map.put(st.obl || %{}, "surfaced", Map.put(seen, key, Polianka.Root.Text.iso(now(st))))}
      {:reply, true, st |> Outbox.queue(it, nil, false) |> save()}
    end
  end

  # the audit scan's snapshot of changed paths, swapped under the repo lock (persisted in obl)
  def on_audit_swap(cur, st) do
    obl = st.obl || %{}
    {:reply, obl["audit_snapshot"], save(%{st | obl: Map.put(obl, "audit_snapshot", cur)})}
  end

  def on_obl(op, args, st) do
    obl = st.obl || Obligations.new()

    obl =
      case op do
        :message -> apply(Obligations, :note_message, [obl | args] ++ [now(st)])
        :declare_waiting -> apply(Obligations, :declare_waiting, [obl | args] ++ [now(st)])
        op when op in [:answered, :forget] -> apply(Obligations, op, [obl | args])
      end

    {:reply, :ok, save(%{st | obl: obl})}
  end

  def on_action(a, st) do
    a = Map.new(a, fn {k, v} -> {to_string(k), v} end)
    {:reply, :ok, st |> Outbox.queue(Items.action(a, now(st)), nil, false) |> save()}
  end

  def on_line(key, text, needs, st) do
    it = %{
      "key" => key,
      "kind" => "line",
      "needs" => needs == true,
      "at" => Polianka.Root.Text.iso(now(st)),
      "line" => to_string(text),
      "item" => %{}
    }

    {:reply, :ok, st |> Outbox.queue(it, nil, false) |> save()}
  end

  def on_drop(key, st) do
    {ch, q} = MgrQueue.drop(st.q, key)
    {:reply, ch, save(%{st | q: q})}
  end

  def on_confirm(id, st) do
    {ch, st} = Outbox.confirm_now(st, id)
    {:reply, ch, st}
  end

  def on_flush(force, st) do
    {sent, st} = Outbox.do_flush(st, force)
    {:reply, sent, st}
  end

  def on_wake(source, detail, st) do
    {n, log, recs} = Wakes.record(st.wakes, source, detail, now(st))
    if n > Wakes.budget(), do: Logger.warning(log), else: Logger.info(log)
    {:reply, n, save(%{st | wakes: recs})}
  end

  def on_obligations(fun, st) do
    obl = fun.(st.obl)
    {:reply, :ok, save(%{st | obl: obl})}
  end

  def on_ledger(lines, st),
    do:
      {:reply, :ok,
       save(%{st | ledger: Polianka.Root.Ledger.merge_lines(st.ledger, lines) |> Polianka.Root.Ledger.refold_lines()})}

  def on_view(m, st) do
    old = st.view["presence"]
    st = save(%{st | view: Map.merge(st.view, m)})
    {:reply, :ok, Sweeps.late_conversion(st, old, st.view["presence"])}
  end

  def on_answer(ask, text, ans, ctx, st) do
    ask = if ask["session"] in [nil, ""], do: Map.put(ask, "session", st.root_sid), else: ask
    # G32: the guard/module hooks (audit worktree, pre_approval ...) come from the host's :extra MFA
    base = %{root_sid: st.root_sid}

    base =
      if f = st.o[:extra], do: Map.put(base, :extra, fn k, a, an -> safe(fn -> cb(f, [k, a, an]) end) end), else: base

    route = AskRouting.route(ask, text, ans, Map.merge(base, ctx))

    # a handler answer with no handler wired is refused with an error reply, never dropped as if delivered
    if match?({:handler, _, _, _}, route) and st.o[:handler] == nil do
      Logger.error("root #{st.topic}: #{elem(route, 1)} answer #{ask["id"]} refused: no handler wired")
      {:reply, {:error, :no_handler}, st}
    else
      {:reply, route, route_answer(route, ask, st)}
    end
  end

  # the state effect of a routed answer (the reply is the route itself)
  defp route_answer({:manager, t, how}, ask, st),
    do: Outbox.deliver_async(st, {:answer, ask["id"]}, st.root_sid, t, how)

  defp route_answer({:child, sid, t}, ask, st), do: Outbox.deliver_async(st, {:answer, ask["id"]}, sid, t, "follow_up")

  # the edge queues it on the session's after-restart inputs when no handler is wired: kept here
  defp route_answer({:hold, sid, t}, ask, st) do
    if f = st.o[:handler] do
      run_task(fn -> cb(f, [{:handler, :hold, Map.put(ask, "session", sid), %{"text" => t}}]) end)
      st
    else
      save(%{st | held: st.held ++ [%{"session" => sid, "ask" => ask["id"], "text" => t}]})
    end
  end

  defp route_answer({:unknown, sid}, _ask, st) do
    Logger.info("root #{st.topic}: answer for unknown session #{sid} kept")
    st
  end

  defp route_answer({:handler, _, _, _} = h, _ask, st) do
    if f = st.o[:handler], do: run_task(fn -> cb(f, [h]) end)
    st
  end

  def on_state(st),
    do:
      {:reply,
       st |> Map.from_struct() |> Map.drop([:o, :tasks, :flush_t, :sub_ref, :resume_t, :export_t, :late_done, :wr]), st}

  def on_persist(st) do
    st = save(st)
    _ = Latest.flush(st.wr)
    {:reply, :ok, st}
  end
end
