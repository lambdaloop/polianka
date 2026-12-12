defmodule Polianka.Root.Server.Sweeps do
  @moduledoc false

  require Logger
  import Polianka.Root.Server.Base
  alias Polianka.Asks.ProseNudge
  alias Polianka.Root.MgrQueue
  alias Polianka.Root.Obligations
  alias Polianka.Root.Stale
  alias Polianka.Root.Wakes
  alias Polianka.Topic.Owner
  alias Polianka.Root.Server.{Outbox, Recovery}
  @call_ms 2_000

  def overdue(%{root_sid: nil} = st), do: st

  def overdue(st) do
    v = Recovery.obl_view(st)

    case Obligations.take_overdue(v, now(st)) do
      {[], _} ->
        if Obligations.overdue_open?(v, now(st)), do: st, else: drop_overdue(st)

      {over, store} ->
        lines =
          Enum.map(
            over,
            &"- #{&1["owner_name"]} waits on you · #{Obligations.age_text(&1["age_s"])} (#{&1["kind"]} #{&1["ref"]}): #{&1["text"]}"
          )

        item = %{
          "key" => "overdue",
          "kind" => "ledger",
          "needs" => true,
          "at" => Polianka.Root.Text.iso(now(st)),
          "line" => "Overdue, waiting on you:\n" <> Enum.join(lines, "\n")
        }

        {_, _, recs} = Wakes.record(st.wakes, "overdue", Enum.map_join(over, ", ", & &1["id"]), now(st))
        %{st | obl: store, wakes: recs, q: MgrQueue.add(st.q, item)} |> save()
    end
  end

  # the pending Overdue item is stale once nothing owed by the manager is past OVERDUE any more
  defp drop_overdue(st) do
    case MgrQueue.drop(st.q, "overdue") do
      {true, q} -> save(%{st | q: q})
      {false, _} -> st
    end
  end

  # children.ts 2273-2283: a report satisfies those waiting on the child; for the manager it records or
  # clears the need (an errored report being auto-resumed changes nothing yet).
  def note_report(st, r) do
    sid = r["session"]
    obl = st.obl || Obligations.new()
    obl = if r["reason"] == "done", do: elem(Obligations.satisfy(obl, sid), 1), else: obl

    obl =
      cond do
        r["retrying"] == true and r["reason"] == "errored" ->
          obl

        r["reason"] in ["blocked", "errored", "aborted"] or r["next"] == "manager" ->
          Obligations.note_needs(obl, r, now(st))

        true ->
          Obligations.clear_needs(obl, sid)
      end

    %{st | obl: obl}
  end

  # o[:proposals] = %{read: {m, f, a} (table -> rows), emit: {m, f, a} (type, node, payload)}: projection
  # reads and event appends run in a task, never in this loop
  def proposal_sweep(st) do
    case st.o[:proposals] do
      %{read: _, emit: _} = o ->
        me = self()
        seen = Map.keys((st.obl || %{})["surfaced"] || %{})
        o = Map.put(o, :now, now(st))

        o =
          case st.o[:nudge] do
            %{send: f} -> Map.put(o, :note, &cb(f, [&1, &2]))
            _ -> o
          end

        run_task(fn ->
          {_, lines} = Polianka.Root.Sweep.run(o, seen)
          kids = obligation_kids(o, st.root_sid)
          if kids, do: Polianka.Root.Server.put_obligation_children(me, kids)
          Enum.each(lines, &GenServer.call(me, {:surfaced, &1["key"], &1["line"]}, @call_ms))
        end)

        st

      _ ->
        st
    end
  end

  # C32 (TS children.ts post-turn watchNudge): o[:nudge] = %{intents: f(node), watches: f(node),
  # send: f(sid, text)}; a done turn whose run began a job intent with no watch gets one nudge per run
  def nudge(st, sid, "done") do
    with %{} = o <- st.o[:nudge],
         {start, false} <- Map.get(Map.get(st, :runs) || %{}, sid, {0, false}),
         text when is_binary(text) <-
           safe(fn ->
             Polianka.Watches.Nudge.text(List.wrap(cb(o.intents, [sid])), List.wrap(cb(o.watches, [sid])), sid, start)
           end) do
      run_task(fn -> cb(o.send, [sid, text]) end)
      Map.put(st, :runs, Map.put(Map.get(st, :runs) || %{}, sid, {start, true}))
    else
      _ -> st
    end
  end

  def nudge(st, _sid, _), do: st

  # a done turn that ends on a question for Lili in prose, with no card open, gets one line asking for a
  # hub_ask card (o[:nudge].asks = f(sid) -> the topic's asks rows); at most once per session per 30 min,
  # so the turn that answers the nudge cannot loop; the asks are read only when the text matches
  @ask_nudge_ms 30 * 60_000

  def prose_nudge(st, sid, %{"outcome" => "done", "last_text" => last}) when is_binary(last) do
    seen = Map.get(st, :ask_nudged) || %{}
    n = now(st)

    with %{asks: asks, send: f} <- st.o[:nudge],
         true <- n - Map.get(seen, sid, n - @ask_nudge_ms) >= @ask_nudge_ms,
         true <- ProseNudge.prose?(last),
         text when is_binary(text) <-
           safe(fn -> ProseNudge.text(last, List.wrap(cb(asks, [sid])), sid) end) do
      run_task(fn -> cb(f, [sid, text]) end)
      Map.put(st, :ask_nudged, Map.put(seen, sid, n))
    else
      _ -> st
    end
  end

  def prose_nudge(st, _sid, _t), do: st

  # o[:audit] = %{repo, sessions: {m, f, a} (-> [%{id name write}]), emit: {m, f, a}}: after a turn ends,
  # open the tracked-code audit card (AuditScan) in a task, throttled like TS (10 s)
  # C30 (TS guardrt.ts audit): an unsandboxed session's turn skips the throttle; a throttled one runs
  # once the window ends (one deferred scan) so edits right after another audit are not missed
  def audit(st, sid, unsandboxed?) do
    a = st.o[:audit]
    last = (st.obl || %{})["audit_at"] || 0
    n = now(st)
    throttle = Polianka.Root.AuditScan.throttle_ms()

    cond do
      is_map(a) and (unsandboxed? or n - last >= throttle) ->
        audit_now(st, sid, a, n)

      is_map(a) ->
        # every throttled session is a suspect of the one deferred scan, not only the first
        st = Map.update(st, :audit_pending, [sid], &Enum.uniq([sid | &1]))

        if Map.get(st, :audit_t) == nil,
          do: Map.put(st, :audit_t, Process.send_after(self(), {:audit_deferred, sid}, max(0, throttle - (n - last)))),
          else: st

      true ->
        st
    end
  end

  def audit_now(st, sid, a, n) do
    me = self()
    root = st.root_sid

    run_task(fn ->
      o = %{
        repo: a.repo,
        sessions: cb(a.sessions, []),
        suspect_sids: List.wrap(sid),
        root_sid: root,
        now: n,
        emit: a[:emit],
        notify: a[:notify],
        swap: &GenServer.call(me, {:audit_swap, &1}, @call_ms)
      }

      case Polianka.Root.AuditScan.scan(o) do
        {:ok, _, nil} -> :ok
        {:ok, _, ask} -> Logger.info("root: audit card #{ask["id"]} for #{inspect(get_in(ask, ["audit", "paths"]))}")
        e -> Logger.info("root: audit scan skipped: #{inspect(e, limit: 5)}")
      end
    end)

    %{st | obl: Map.put(st.obl || %{}, "audit_at", n)}
  end

  # a probe that has not answered after this long is given up on (its task died with no reply)
  @probe_ms 60_000

  # the `live` and `gate` callbacks reach into the edge: they run in a task, which sends the context back.
  # One probe at a time: a sweep that finds one still out leaves it alone, so a slow edge cannot pile up tasks
  # whose answers would arrive out of order. A probe that crashed answers `:failed`; one that vanished
  # without answering is dropped after `@probe_ms`.
  def stale_tick(st) do
    case st.o[:release] do
      %{live: live} = rel ->
        n = now(st)

        case st.stale_probe do
          {_ref, at} when n - at < @probe_ms -> st
          _ -> start_probe(st, rel, live, n)
        end

      _ ->
        st
    end
  end

  defp start_probe(st, rel, live, n) do
    me = self()
    ref = make_ref()
    auto = Map.get(rel, :auto, true)

    run_task(fn ->
      ctx =
        try do
          gate = (rel[:gate] && rel[:gate].()) || %{idle: true, why: nil}
          %{now: n, live: safe(live), auto: auto, gate: gate}
        catch
          k, e ->
            Logger.warning("root stale probe #{k}: #{inspect(e, limit: 5)}")
            :failed
        end

      send(me, {:stale_ctx, ref, ctx})
    end)

    %{st | stale_probe: {ref, n}}
  end

  # the answer of `stale_tick`: advance the watch, relaunch when it says so. An answer is applied once and only
  # if it is newer than the last one applied (a stale answer must not move the watch back in time).
  def stale_decide(st, ref, ctx) do
    case st.stale_probe do
      {^ref, _} -> stale_apply(%{st | stale_probe: nil}, ctx)
      # a probe we already gave up on
      _ -> st
    end
  end

  # an answer from before probes were tracked (sent by code that ran before a hot load)
  def stale_decide(st, ctx), do: stale_apply(st, ctx)

  defp stale_apply(st, :failed), do: st

  defp stale_apply(%{stale_at: last} = st, %{now: n}) when n <= last, do: st

  defp stale_apply(st, ctx) do
    {d, w} = Stale.tick(st.watch, ctx)
    rel = st.o[:release] || %{}
    if d.kind == "relaunch" and rel[:relaunch], do: run_task(fn -> rel.relaunch.(d.live) end)
    save(%{st | watch: w, stale_at: ctx.now})
  end

  # R13: presence no longer changes anything; every sweep converts asks open for 10 min
  def late_conversion(st, _old, _new), do: st

  def late_sweep(st), do: run_late(st, %{})

  @late_task_ms 120_000

  def run_late(st, presence) do
    case st.o[:proposals] do
      %{read: r, emit: e} -> if(late_running?(), do: st, else: start_late(st, r, e, presence))
      _ -> st
    end
  end

  # one conversion task at a time: two tasks that read the asks before either marked its ids converted them twice
  # (a task that never reports back is given up on after @late_task_ms)
  defp late_running? do
    case Process.get(:late_running) do
      nil -> false
      until -> System.monotonic_time(:millisecond) < until
    end
  end

  defp start_late(st, r, e, presence) do
    forced = match?(%{"state" => "away"}, presence["forced"])
    n = now(st)
    me = self()
    # ids handed to a conversion task: a sweep before its events are readable must not convert twice
    done = Map.get(st, :late_done) || MapSet.new()
    Process.put(:late_running, System.monotonic_time(:millisecond) + @late_task_ms)

    run_task(fn ->
      try do
        asks = Enum.reject(List.wrap(cb(r, ["asks"])), &(is_map(&1) and MapSet.member?(done, &1["id"])))
        plan = Polianka.Root.LateConversion.plan(asks, forced: forced, now: n)
        ids = for {"ask.answered", _, pl} <- plan.events, do: pl["ask"]
        # marked before the events are written: a sweep that runs meanwhile must not convert them again
        send(me, {:late_done, ids})
        emit_late(plan.events, e, me, ids)
        for {sid, text} <- plan.delivers, do: send(me, {:late_deliver, sid, text})
      after
        send(me, :late_finished)
      end
    end)

    st
  end

  # a failed write gives the ids back, so the next sweep converts those asks again
  defp emit_late(events, e, me, ids) do
    for {t, node, pl} <- events, do: cb(e, [t, node, pl])
  catch
    k, err ->
      send(me, {:late_undo, ids})
      :erlang.raise(k, err, __STACKTRACE__)
  end

  def sweep(st) do
    follow_events(st)
    st = st |> Outbox.schedule_sweep() |> Outbox.subscribe() |> Outbox.resubmit_open()
    # ask timers (overdue reminders, ask conversion) stand still while a migration window freezes the topic (W7)
    frozen = Owner.frozen?(st.topic)
    st = if frozen, do: st, else: overdue(st)
    st = proposal_sweep(st)
    st = stale_tick(st)
    st = if frozen, do: st, else: late_sweep(st)
    {_, st} = Outbox.do_flush(st, false)
    st
  end

  def follow_events(st) do
    unless Process.get(:obl_followed) do
      if Polianka.Locality.core_pubsub?() && Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) == :ok,
        do: Process.put(:obl_followed, true)
    end

    st
  end

  def obligation_kids(%{read: read}, root) do
    case cb_call(read, ["sessions"]) do
      rows when is_list(rows) ->
        rows
        |> Enum.filter(&(is_map(&1) and &1["id"] != root and &1["status"] not in ["complete", "stopped", "killed"]))

      _ ->
        nil
    end
  rescue
    _ -> nil
  end
end
