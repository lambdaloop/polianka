defmodule Polianka.Root.Server do
  @moduledoc """
  One per topic on the edge (started by `Polianka.Edge.Runtime`): the topic root's state that the TS
  RootRuntime keeps in memory + files, around the pure `Polianka.Root.*` modules.

  Holds: the manager queue (`MgrQueue`), the wake budget (`Wakes`), the obligations store
  (`Obligations`), the stale-release watch (`Stale`), the ledger lines and the prompt view
  (topic, presence, autonomy, actions, tv, models line). Every change is saved to
  `<dir>/root.json` by a writer process (`Polianka.Persist.Latest`): the call path encodes and
  queues the bytes, and newer saves replace a pending one, so a slow disk never holds a call.
  A crash loses at most the last write, not the calls: on start, batches that were in flight (sent,
  never confirmed) go back to pending and are sent again, once. A clean stop waits for the write.
  `persist/1` is the barrier for tests that read the file.

  No long work in the loop: deliveries run in tasks under `Polianka.Tasks` with a timeout
  (`:deliver_ms`, default 5 s); the result comes back as a message. Timers: the group window
  (`MgrQueue.next_due`), the redelivery sweep + overdue obligations + stale-release tick every
  `:sweep_ms` (default 60 s), and a retry 5 s after a failed or not-ready flush.

  Options: `:topic` (required), `:dir` (state dir, required), `:root_sid` (the manager's session id),
  `:name`, `:deliver` (`fn sid, text, how -> :ok | {:error, _}`; `how` is `"follow_up"` | `"steer"`),
  `:ready` (`fn -> bool`, pi bound / not on hold), `:subscribe` (`fn sid -> {:ok, pid} | _`: subscribe
  this process to the manager session's events, `{:session_event, sid, ev}`), `:idle` (`fn -> bool`,
  the manager session has no turn running and no queued follow-up), `:confirm_on_send` (default false;
  true confirms a batch as soon as the session accepted it), `:group_wait_ms`, `:redeliver_ms`,
  `:deliver_ms`, `:sweep_ms`, `:now` (`fn -> ms`), `:handler` (`fn route -> any` for ask routes owned
  by other runtimes), `:release` (`%{mine, live: fn -> sha, auto: bool, relaunch: fn sha -> any}`).

  """
  use GenServer
  require Logger
  @vsn 2

  alias Polianka.Persist.Latest
  alias Polianka.Root.{AskRouting, MgrQueue, Obligations, Stale, Wakes}
  alias Polianka.Wake.{AutoResume, Items}

  @call_ms 2_000
  @retry_ms 5_000
  # TS mgrqueue groupWaitMs: what collects within 60 s wakes the manager once
  @group_wait_ms 60_000
  # TS jcode-root.ts: export to pi 15 s after the manager settles (debounced)

  defmodule State do
    @moduledoc false
    # vsn 2: struct (vsn 1 was a plain map); acc/sub/sub_ref/seq for consume-confirmation
    defstruct vsn: 2, o: [], topic: nil, root_sid: nil, file: nil, wr: nil, q: nil, wakes: [], obl: %{}, ledger: [],
              view: %{}, held: [], watch: nil, tasks: %{}, flush_t: nil, sub: nil, sub_ref: nil, seq: 0, resume: %{}, resume_t: nil, export_t: nil, notices: [], timings: %{}, late_done: nil

    @type t :: %__MODULE__{vsn: pos_integer(), o: keyword(), topic: String.t() | nil, root_sid: String.t() | nil}
  end

  # ------------------------------------------------------------ API

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Start without a link: for a caller that links the pid itself (a task that exits would take a linked parent's child with it)."
  def start(opts), do: GenServer.start(__MODULE__, opts, Keyword.take(opts, [:name]))

  def child_spec(opts),
    do: %{id: {__MODULE__, opts[:topic]}, start: {__MODULE__, :start_link, [opts]}, restart: :transient}

  @doc "Queue an item for the manager (`key kind at needs line item`); keep-last per key."
  def enqueue(s, item), do: GenServer.call(s, {:enqueue, item}, @call_ms)
  def drop(s, key), do: GenServer.call(s, {:drop, key}, @call_ms)
  @doc "pi consumed batch `id` (message_end)."
  def confirm(s, id), do: GenServer.call(s, {:confirm, id}, @call_ms)
  def flush(s, force \\ true), do: GenServer.call(s, {:flush, force}, @call_ms)
  @doc "Count one manager wake; returns the count in the 14 h window."
  def record_wake(s, source, detail), do: GenServer.call(s, {:wake, source, detail}, @call_ms)
  @doc "Apply `fun` to the obligations store (`%{waits needs msgs nudged}`), e.g. note a need or a message."
  def update_obligations(s, fun), do: GenServer.call(s, {:obligations, fun}, @call_ms)
  @doc "`from` messaged the manager (it owes an answer until `answered/2`)."
  def note_message(s, from, text), do: GenServer.call(s, {:obl, :message, [from, text]}, @call_ms)
  @doc "The manager answered `to` (message/follow-up sent to it): its message and need are settled."
  def answered(s, to), do: GenServer.call(s, {:obl, :answered, [to]}, @call_ms)
  @doc "`sid` ended or was removed: nothing is owed to or by it."
  def forget(s, sid), do: GenServer.call(s, {:obl, :forget, [sid]}, @call_ms)
  @doc "`sid` waits on `targets` (session ids; spawn/hub_status waiting_on)."
  def declare_waiting(s, sid, targets), do: GenServer.call(s, {:obl, :declare_waiting, [sid, List.wrap(targets)]}, @call_ms)
  @doc "Children (session maps `id status name pending_inputs run`) the overdue sweep looks at."
  def put_obligation_children(s, kids), do: put_view(s, %{"obligation_children" => Obligations.children(kids)})
  def append_ledger(s, lines), do: GenServer.call(s, {:ledger, List.wrap(lines)}, @call_ms)
  @doc "Merge prompt-view fields (topic, presence, autonomy, actions, tv, models_line, root_model ...)."
  def put_view(s, map), do: GenServer.call(s, {:view, map}, @call_ms)
  @doc "The root state view `Polianka.Root.PromptsRt` / `Prompts.compose/3` take; `children` from the caller's registry."
  def root_view(s, children \\ [], timeout \\ @call_ms), do: GenServer.call(s, {:root_view, children}, timeout)
  @doc "Route Lili's answer (`AskRouting.route/4`) and carry it out. ctx: children, manager_idle."
  def deliver_answer(s, ask, text, ans, ctx \\ %{}), do: GenServer.call(s, {:answer, ask, text, ans, ctx}, @call_ms)
  @doc """
  A session's turn ended (`outcome` done | errored | aborted, `error`, `name`, `stopped_by`, `last_text`).
  Errored: classify, schedule an auto-resume with backoff (persisted, re-armed after a restart) and
  return the plan for the turn.ended/turn.error events (`Native.protocol_events/1`, payload
  `turn.auto_resume`); a child's failed-for-good or aborted turn wakes the manager. Returns plan | nil.
  """
  def turn_ended(s, sid, t), do: GenServer.call(s, {:turn_ended, sid, t}, @call_ms)
  @doc "`sid` started a turn some other way: drop its pending auto-resume (keep the failure count)."
  def turn_started(s, sid), do: GenServer.cast(s, {:turn_started, sid})
  @doc "A child report (`session name reason takeaway next retrying`): queue a wake when it needs the manager, else drop the earlier one."
  def report(s, r), do: GenServer.call(s, {:report, r}, @call_ms)
  @doc "An action outcome (`id name status summary`) for the manager (coalesced)."
  def action_outcome(s, a), do: GenServer.call(s, {:action, a}, @call_ms)
  @doc "A plain line for the manager (TS managerLine), coalesced under `key`; `needs` wakes it."
  def line(s, key, text, needs), do: GenServer.call(s, {:line, key, text, needs}, @call_ms)
  @doc "J63 (TS ui.notify -> polianka.notice): logged, and a passive `[polianka] text` line for the manager (no wake)."
  def notice(s, text), do: GenServer.call(s, {:notice, text}, @call_ms)
  @doc "The running Root.Server of `topic` on this node, or nil (for callers without the runtime's roots map)."
  def whereis(topic) do
    case :persistent_term.get({__MODULE__, topic}, nil) do
      pid when is_pid(pid) -> if Process.alive?(pid), do: pid
      _ -> nil
    end
  end

  def state(s), do: GenServer.call(s, :state, @call_ms)

  @doc "Save the current state now and wait until it is on disk (tests that read `root.json`)."
  def persist(s), do: GenServer.call(s, :persist, 30_000)

  # ------------------------------------------------------------ server

  @impl true
  def init(opts) do
    Keyword.fetch!(opts, :dir)
    Keyword.fetch!(opts, :topic)
    # file IO in handle_continue: start_link returns at once (the caller is the shared edge runtime).
    # Trap exits so a node stop (the runtime's :shutdown reaches us over the link) runs terminate/2
    # and saves a clean marker; otherwise every restart briefs "after an unclean exit".
    Process.flag(:trap_exit, true)
    :persistent_term.put({__MODULE__, opts[:topic]}, self())
    {:ok, phase(%State{o: opts, topic: opts[:topic]}, "root_started"), {:continue, :load}}
  end

  @impl true
  def handle_continue(:load, %State{o: opts} = st0) do
    dir = Keyword.fetch!(opts, :dir)
    File.mkdir_p!(dir)
    # a previous incarnation's writer may still be writing root.json (it outlives a killed owner)
    _ = Latest.settle(Path.join(dir, "root.json"))
    saved = load(Path.join(dir, "root.json"))

    q =
      MgrQueue.new(
        group_wait_ms: Keyword.get(opts, :group_wait_ms, @group_wait_ms),
        redeliver_ms: opts[:redeliver_ms],
        pending: saved["pending"] || [],
        inflight: saved["inflight"] || []
      )
      |> MgrQueue.start()

    rel = opts[:release] || %{}

    st = %State{
      o: opts,
      topic: Keyword.fetch!(opts, :topic),
      root_sid: opts[:root_sid] || saved["root_sid"],
      file: Path.join(dir, "root.json"),
      wr: Latest.new(Path.join(dir, "root.json"), Keyword.fetch!(opts, :topic)),
      q: q,
      wakes: saved["wakes"] || [],
      obl: Map.merge(%{"waits" => %{}, "needs" => %{}, "msgs" => [], "nudged" => %{}}, saved["obligations"] || %{}),
      ledger: saved["ledger_lines"] || [],
      view: saved["view"] || %{},
      held: saved["held"] || [],
      watch: Stale.new_watch(rel[:mine], attempts: saved["stale_attempts"] || %{}),
      tasks: %{},
      flush_t: nil,
      resume: saved["resume"] || %{},
      timings: Map.get(st0, :timings) || %{}
    }

    if q.pending != [], do: Logger.info("root #{st.topic}: #{length(q.pending)} manager message(s) pending after start")
    st = if saved != %{}, do: recovery(st, saved["clean"] == true), else: st
    st = phase(st, "state_loaded")
    save(st)
    send(self(), :flush)
    {:noreply, st |> subscribe() |> schedule_sweep() |> arm_resume()}
  end

  @impl true
  def handle_call({:enqueue, it}, _f, st) do
    it = Map.put_new_lazy(it, "at", fn -> Polianka.Root.Text.iso(now(st)) end)
    st = %{st | q: MgrQueue.add(st.q, it)} |> save()
    {:reply, :ok, arm(st)}
  end

  def handle_call({:turn_ended, sid, t}, _f, st) do
    t = Map.new(t, fn {k, v} -> {to_string(k), v} end)
    n = now(st)

    {plan, res} =
      case t["outcome"] do
        "errored" -> AutoResume.failed(st.resume, sid, Polianka.EdgeLink.Native.classify_error(t["error"] || "error"), n, resume_cfg(st))
        _ -> {nil, AutoResume.ok(st.resume, sid)}
      end

    if plan && plan["in_s"], do: Logger.info("root #{st.topic}: #{sid} turn failed (#{t["error"]}); auto-resume #{plan["attempts"] + 1} in #{AutoResume.in_text(plan["in_s"])}")
    st = %{st | resume: res} |> audit(sid, t["unsandboxed"] == true) |> nudge(sid, t["outcome"])
    # G45/C28: the host's post-turn hook (reviewer settling); never blocks the root
    if f = st.o[:after_turn], do: run_task(fn -> cb(f, [sid, t]) end)
    it = if sid != st.root_sid, do: Items.turn_end(sid, t, plan, n)
    st = if sid != st.root_sid, do: queue(st, it, "report:#{sid}", false), else: st
    st = if it && it["needs"], do: %{st | obl: Obligations.note_needs(st.obl, it["item"], n)}, else: st
    {:reply, plan, st |> save() |> arm_resume()}
  end

  def handle_call({:turn_started, sid}, _f, st), do: {:reply, :ok, do_turn_started(sid, st)}

  def handle_call({:report, r}, _f, st) do
    r = Map.new(r, fn {k, v} -> {to_string(k), v} end)
    # a quiet (done/fyi) report stays a card in the manager's next wake batch (fyi: true); needs wakes it
    {:reply, :ok, st |> queue(Items.report(r, now(st), fyi: r["fyi"] == true), "report:#{r["session"]}", true) |> note_report(r) |> save()}
  end

  # a stuck proposal the sweep task found: queued for the manager once per key
  def handle_call({:surfaced, key, line}, _f, st) do
    seen = (st.obl || %{})["surfaced"] || %{}

    if Map.has_key?(seen, key) do
      {:reply, false, st}
    else
      it = %{"key" => key, "kind" => "line", "needs" => true, "at" => Polianka.Root.Text.iso(now(st)), "line" => line, "item" => %{}}
      st = %{st | obl: Map.put(st.obl || %{}, "surfaced", Map.put(seen, key, Polianka.Root.Text.iso(now(st))))}
      {:reply, true, st |> queue(it, nil, false) |> save()}
    end
  end

  # the audit scan's snapshot of changed paths, swapped under the repo lock (persisted in obl)
  def handle_call({:audit_swap, cur}, _f, st) do
    obl = st.obl || %{}
    {:reply, obl["audit_snapshot"], save(%{st | obl: Map.put(obl, "audit_snapshot", cur)})}
  end

  def handle_call({:obl, op, args}, _f, st) do
    obl = st.obl || Obligations.new()

    obl =
      case op do
        :message -> apply(Obligations, :note_message, [obl | args] ++ [now(st)])
        :declare_waiting -> apply(Obligations, :declare_waiting, [obl | args] ++ [now(st)])
        op when op in [:answered, :forget] -> apply(Obligations, op, [obl | args])
      end

    {:reply, :ok, save(%{st | obl: obl})}
  end

  def handle_call({:action, a}, _f, st) do
    a = Map.new(a, fn {k, v} -> {to_string(k), v} end)
    {:reply, :ok, st |> queue(Items.action(a, now(st)), nil, false) |> save()}
  end

  def handle_call({:line, key, text, needs}, _f, st) do
    it = %{"key" => key, "kind" => "line", "needs" => needs == true, "at" => Polianka.Root.Text.iso(now(st)),
           "line" => to_string(text), "item" => %{}}
    {:reply, :ok, st |> queue(it, nil, false) |> save()}
  end

  def handle_call({:notice, text}, _f, st), do: {:reply, :ok, notice_line(st, text)}

  def handle_call({:drop, key}, _f, st) do
    {ch, q} = MgrQueue.drop(st.q, key)
    {:reply, ch, save(%{st | q: q})}
  end

  def handle_call({:confirm, id}, _f, st) do
    {ch, q} = MgrQueue.confirm(st.q, id)
    {:reply, ch, save(%{st | q: q})}
  end

  def handle_call({:flush, force}, _f, st) do
    {sent, st} = do_flush(st, force)
    {:reply, sent, st}
  end

  def handle_call({:wake, source, detail}, _f, st) do
    {n, log, recs} = Wakes.record(st.wakes, source, detail, now(st))
    if n > Wakes.budget(), do: Logger.warning(log), else: Logger.info(log)
    {:reply, n, save(%{st | wakes: recs})}
  end

  def handle_call({:obligations, fun}, _f, st) do
    obl = fun.(st.obl)
    {:reply, :ok, save(%{st | obl: obl})}
  end

  def handle_call({:ledger, lines}, _f, st), do: {:reply, :ok, save(%{st | ledger: Polianka.Root.Ledger.merge_lines(st.ledger, lines) |> Polianka.Root.Ledger.refold_lines()})}
  def handle_call({:view, m}, _f, st) do
    old = st.view["presence"]
    st = save(%{st | view: Map.merge(st.view, m)})
    {:reply, :ok, late_conversion(st, old, st.view["presence"])}
  end
  def handle_call({:root_view, children}, _f, st), do: {:reply, view(st, children), st}

  def handle_call({:answer, ask, text, ans, ctx}, _f, st) do
    ask = if ask["session"] in [nil, ""], do: Map.put(ask, "session", st.root_sid), else: ask
    # G32: the guard/module hooks (audit worktree, pre_approval ...) come from the host's :extra MFA
    base = %{root_sid: st.root_sid}
    base = if f = st.o[:extra], do: Map.put(base, :extra, fn k, a, an -> safe(fn -> cb(f, [k, a, an]) end) end), else: base
    route = AskRouting.route(ask, text, ans, Map.merge(base, ctx))

    st =
      case route do
        {:manager, t, how} -> deliver_async(st, {:answer, ask["id"]}, st.root_sid, t, how)
        {:child, sid, t} -> deliver_async(st, {:answer, ask["id"]}, sid, t, "follow_up")
        # C31: the edge queues it on the session's after-restart inputs (no handler: kept here)
        {:hold, sid, t} ->
          if f = st.o[:handler],
            do: (run_task(fn -> cb(f, [{:handler, :hold, Map.put(ask, "session", sid), %{"text" => t}}]) end); st),
            else: save(%{st | held: st.held ++ [%{"session" => sid, "ask" => ask["id"], "text" => t}]})
        {:unknown, sid} -> Logger.info("root #{st.topic}: answer for unknown session #{sid} kept"); st
        {:handler, _, _, _} = h -> (if f = st.o[:handler], do: run_task(fn -> cb(f, [h]) end)); st
      end

    {:reply, route, st}
  end

  def handle_call(:state, _f, st), do: {:reply, st |> Map.from_struct() |> Map.drop([:o, :tasks, :flush_t, :sub_ref, :resume_t, :export_t, :late_done, :wr]), st}

  def handle_call(:persist, _f, st) do
    st = save(st)
    _ = Latest.flush(st.wr)
    {:reply, :ok, st}
  end

  # a session's turn start is a note for the manager: the session never waits for the root to take it
  @impl true
  def handle_cast({:turn_started, sid}, st), do: {:noreply, do_turn_started(sid, st)}

  defp do_turn_started(sid, st) do
    st = %{st | resume: AutoResume.started(st.resume, sid)}
    st = Map.put(st, :runs, Map.put(Map.get(st, :runs) || %{}, sid, {now(st), false}))
    st = if sid == st.root_sid, do: release(%{st | obl: Obligations.ack_manager(st.obl, now(st))}), else: st
    st = if sid == st.root_sid and not Map.has_key?(st.timings, "manager_ready"), do: phase(st, "manager_ready"), else: st
    st |> save() |> arm_resume() |> arm()
  end

  @impl true
  def handle_info({:late_done, ids}, st),
    do: {:noreply, Map.put(st, :late_done, Enum.into(ids, (Map.get(st, :late_done) || MapSet.new())))}

  def handle_info({:late_deliver, sid, text}, st), do: {:noreply, deliver_async(st, {:late, sid}, sid, text, "follow_up")}

  def handle_info(:flush, st) do
    {_, st} = do_flush(%{st | flush_t: nil}, false)
    {:noreply, st}
  end

  def handle_info(:sweep, st) do
    follow_events(st)
    st = st |> schedule_sweep() |> subscribe()
    t = now(st)
    # TS redeliverMs. An accepted batch sits in the session's persisted follow-up queue while we watch
    # the session: it is confirmed by the turn that took it or re-sent when the session dies, not here.
    {stale, _keep} = Enum.split_with(st.q.inflight, &(t - (Polianka.Root.Text.parse_iso_ms(&1["sent_at"]) || 0) > st.q.redeliver_ms and not in_task?(st, &1["id"]) and not &1["accepted"]))
    st = Enum.reduce(stale, st, &unsend(&2, &1["id"]))
    st = overdue(st)
    st = proposal_sweep(st)
    st = stale_tick(st)
    st = late_sweep(st)
    {_, st} = do_flush(st, false)
    {:noreply, st}
  end

  # a delivery task finished
  def handle_info({ref, res}, st) when is_reference(ref) and is_map_key(st.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(st, ref, res)}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, st) when is_map_key(st.tasks, ref),
    do: {:noreply, done(st, ref, {:error, {:down, reason}})}

  # the manager session process died: what it accepted but had not consumed is lost with it
  def handle_info({:DOWN, ref, :process, _, reason}, %State{sub_ref: ref} = st) do
    # D3: what the session accepted is in its persisted queue (or already in jcode's history); sending it
    # again made the manager see each batch twice. It stays in flight until a turn settles it.
    Logger.warning("root #{st.topic}: manager session down (#{inspect(reason, limit: 5)}); accepted messages stay with its saved queue")
    Process.send_after(self(), :resubscribe, st.o[:retry_ms] || @retry_ms)
    {:noreply, %{st | sub: nil, sub_ref: nil} |> retry()}
  end

  def handle_info(:auto_resume, st) do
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
          resume_one(acc, sid, s)
        end
      end)

    {:noreply, st |> save() |> arm_resume()}
  end

  def handle_info(:resubscribe, st), do: {:noreply, subscribe(st)}

  # TS message_end for the wake (root.ts: mq_batch confirm). jcode has no per-message consume event; a turn
  # ends and the session is idle (no queued follow-up) => everything it accepted before was consumed.
  def handle_info({:session_event, sid, %{"ev" => "turn_done"} = ev}, %State{root_sid: sid} = st) do
    # an errored turn keeps a hold (the auto-resume releases it); a good one settles it
    st = %{st | seq: st.seq + 1}
    st = if get_in(ev, ["turn", "outcome"]) == "errored", do: st, else: release(st)
    st = arm(st)
    seq = st.seq
    me = self()
    case st.o[:idle] do
      nil -> {:noreply, confirm_accepted(st, seq)}
      f -> run_task(fn -> send(me, {:idle_at, seq, safe(fn -> cb(f, []) end) == true}) end); {:noreply, st}
    end
  end

  # a failed manager turn: what it accepted goes back to the queue, but is HELD (not re-sent at once).
  # It leaves with the auto-resume (one turn: the resume line plus the batch), with the next turn
  # anything else starts, or when the manager settles. Re-sending at once doubled the manager's
  # turns and, on a persistent error, looped every retry_ms past the auto-resume backoff.
  def handle_info({:session_event, sid, %{"ev" => "turn_failed"}}, %State{root_sid: sid} = st),
    do: {:noreply, st |> unsend_accepted() |> mark_failed_in_flight() |> hold() |> save() |> arm()}

  def handle_info({:session_event, sid, %{"ev" => "session_errored"}}, %State{root_sid: sid} = st),
    do: {:noreply, st |> unsend_accepted() |> retry()}

  # obligations from the topic's committed events (TS root.ts writers): messages owed an answer,
  # answers sent, waiting_on, sessions that ended
  def handle_info({:appended, topic, evs}, %State{topic: topic} = st) do
    evs = Polianka.Boundary.Event.parse_events(evs)
    obl = obl_from_events(st.obl || Obligations.new(), st.root_sid, evs, now(st))
    old = Map.get(st, :ledger) || []
    ledger = ledger_from_events(old, evs)
    st2 = %{st | obl: obl} |> Map.put(:ledger, ledger) |> notify_overrides(old, evs)
    {:noreply, if(obl == st.obl and ledger == old, do: st, else: save(st2))}
  end

  def handle_info({:appended, _, _}, st), do: {:noreply, st}

  # a timer armed before jcode → pi export was removed
  def handle_info(:pi_export, st), do: {:noreply, Map.put(st, :export_t, nil)}

  def handle_info({:idle_at, seq, true}, st), do: {:noreply, confirm_accepted(st, seq)}

  def handle_info({:task_timeout, ref}, st) when is_map_key(st.tasks, ref) do
    {pid, _} = st.tasks[ref]
    Task.Supervisor.terminate_child(Polianka.Tasks, pid)
    Process.demonitor(ref, [:flush])
    {:noreply, done(st, ref, {:error, :timeout})}
  end

  def handle_info({:audit_deferred, sid}, st) do
    st = Map.put(st, :audit_t, nil)
    {:noreply, if(is_map(st.o[:audit]), do: audit_now(st, sid, st.o[:audit], now(st)), else: st)}
  end

  # trapping must not change who can kill us: a linked process exiting :normal is ignored (as without
  # trap_exit), any other exit reason stops us, now through terminate/2
  def handle_info({:EXIT, _pid, :normal}, st), do: {:noreply, st}
  def handle_info({:EXIT, _pid, reason}, st), do: {:stop, reason, st}

  def handle_info(_m, st), do: {:noreply, st}

  @impl true
  def terminate(r, %State{file: f} = st) when is_binary(f) do
    st = save(st, clean_reason?(r))
    _ = Latest.flush(st.wr)
    :ok
  end
  def terminate(_r, _st), do: :ok

  @impl true
  def code_change(_old, %State{vsn: 2} = st, _extra), do: {:ok, struct(State, Map.from_struct(st))}
  # v1: a plain map (v0 had no :held)
  def code_change(_old, %{} = st, _extra) when not is_struct(st, State) do
    m = st |> Map.drop([:__struct__]) |> Map.put_new(:held, []) |> Map.put(:vsn, 2)
    {:ok, struct(State, m)}
  end

  # ------------------------------------------------------------ queue

  defp do_flush(st, force) do
    if held?(st) and not force, do: {false, st}, else: flush_now(st, force)
  end

  defp flush_now(st, force) do
    ready = ready?(st)
    me = self()
    {sent, q} = MgrQueue.flush(st.q, now: now(st), ready: ready, force: force, send: &send(me, {:batch_out, &1}))

    cond do
      sent ->
        st = save(%{st | q: q})
        receive do
          {:batch_out, b} ->
            {st, text} = with_notices(st, MgrQueue.digest_text(b["items"]) <> "\n[mq_batch #{b["id"]}]")
            {true, deliver_async(st, {:batch, b["id"]}, st.root_sid, text, "follow_up")}
        after
          0 -> {true, st}
        end

      st.q.pending != [] and not ready -> {false, retry(%{st | q: q})}
      true -> {false, arm(%{st | q: q})}
    end
  end

  # J55 (TS phaseAt): startup phase timings, ms since the node started; first occurrence kept, logged as `timing <phase> <ms>`
  defp phase(st, name) do
    if Map.has_key?(st.timings || %{}, name) do
      st
    else
      {ms, _} = :erlang.statistics(:wall_clock)
      Logger.info("root #{st.topic}: timing #{name} #{ms}")
      %{st | timings: Map.put(st.timings || %{}, name, ms)}
    end
  end

  defp notice_line(st, text) do
    Logger.warning("root #{st.topic}: #{text}")
    # like pi's triggerTurn:false: held in memory, rides the next message the manager gets
    line = "[polianka] " <> to_string(text)
    %{st | notices: Enum.uniq((st.notices || []) ++ [line]) |> Enum.take(-20)}
  end

  defp with_notices(%{notices: n} = st, text) when is_list(n) and n != [], do: {%{st | notices: []}, Enum.join(n, "\n") <> "\n" <> text}
  defp with_notices(st, text), do: {st, text}

  defp deliver_async(st, what, sid, text, how) do
    f = st.o[:deliver] || {__MODULE__, :no_deliver, []}
    t = Task.Supervisor.async_nolink(Polianka.Tasks, fn -> cb(f, [sid, text, how]) end)
    Process.send_after(self(), {:task_timeout, t.ref}, st.o[:deliver_ms] || 5_000)
    %{st | tasks: Map.put(st.tasks, t.ref, {t.pid, what})}
  end

  defp done(st, ref, res) do
    {{_pid, what}, tasks} = Map.pop(st.tasks, ref)
    st = %{st | tasks: tasks}

    case {what, res} do
      {{:batch, id}, ok} when ok in [:ok, {:ok}] or (is_tuple(ok) and elem(ok, 0) == :ok) ->
        cond do
          # the turn failed while this send was still running: it is held like the accepted ones (see turn_failed)
          failed_in_flight?(st, id) -> st |> unsend(id) |> arm()
          Keyword.get(st.o, :confirm_on_send, false) -> elem(handle_call({:confirm, id}, nil, st), 2)
          true -> accepted(st, id)
        end

      {{:batch, id}, err} ->
        Logger.warning("root #{st.topic}: manager message send failed (#{inspect(err, limit: 5)}); kept")
        retry(unsend(st, id))

      {{:resume, sid}, r} ->
        if r != :ok and not match?({:ok, _}, r), do: notice_line(st, "auto-resume of #{sid} not delivered: #{inspect(r, limit: 5)}"), else: st

      {{:answer, ask}, r} ->
        if r != :ok and not match?({:ok, _}, r), do: notice_line(st, "answer #{ask} not delivered: #{inspect(r, limit: 5)}"), else: st

      # R22 late-conversion notice (was unmatched: every one crashed the root server)
      {{:late, sid}, r} ->
        if r != :ok and not match?({:ok, _}, r), do: notice_line(st, "away-assumption notice to #{sid} not delivered: #{inspect(r, limit: 5)}"), else: st

      {other, r} ->
        Logger.warning("root #{st.topic}: task #{inspect(other)} finished: #{inspect(r, limit: 5)}")
        st
    end
  end

  defp unsend(st, id) do
    {_, q} = MgrQueue.unsend(st.q, id)
    save(%{st | q: q})
  end

  # a batch still being sent when the manager's turn fails: marked, so its send result requeues it held
  defp mark_failed_in_flight(st) do
    inflight = Enum.map(st.q.inflight, &if(!&1["accepted"] and in_task?(st, &1["id"]), do: Map.put(&1, "failed", true), else: &1))
    %{st | q: %{st.q | inflight: inflight}}
  end

  defp failed_in_flight?(st, id), do: Enum.any?(st.q.inflight, &(&1["id"] == id and &1["failed"] == true))

  # the session took batch `id` (queued or started a turn); it waits for the turn that consumes it
  defp accepted(st, id) do
    inflight = Enum.map(st.q.inflight, &(if &1["id"] == id, do: Map.merge(&1, %{"accepted" => true, "acc" => st.seq}), else: &1))
    save(%{st | q: %{st.q | inflight: inflight}})
  end

  defp confirm_accepted(st, seq) do
    {done, keep} = Enum.split_with(st.q.inflight, &(&1["accepted"] && (&1["acc"] || 0) < seq))
    if done == [], do: st, else: save(%{st | q: %{st.q | inflight: keep}})
  end

  defp unsend_accepted(st) do
    st.q.inflight |> Enum.filter(& &1["accepted"]) |> Enum.reduce(st, &unsend(&2, &1["id"]))
  end

  defp subscribe(%State{sub: nil, root_sid: sid} = st) when is_binary(sid) do
    with f when is_function(f, 1) or is_tuple(f) <- st.o[:subscribe],
         {:ok, pid} when is_pid(pid) <- (try do cb(f, [sid]) catch _, _ -> nil end) do
      %{st | sub: pid, sub_ref: Process.monitor(pid)}
    else
      _ -> st
    end
  end

  defp subscribe(st), do: st

  defp in_task?(st, id), do: Enum.any?(st.tasks, fn {_, {_, w}} -> w == {:batch, id} end)

  defp arm(st) do
    if st.flush_t, do: Process.cancel_timer(st.flush_t)

    case MgrQueue.next_due(st.q, now(st)) do
      nil -> %{st | flush_t: nil}
      due -> %{st | flush_t: Process.send_after(self(), :flush, max(0, due - now(st)))}
    end
  end

  defp retry(st) do
    if st.flush_t, do: Process.cancel_timer(st.flush_t)
    %{st | flush_t: Process.send_after(self(), :flush, st.o[:retry_ms] || @retry_ms)}
  end

  # enqueue a wake item (and count it), or drop `drop_key` (keep-last: a later quiet report ends the need)
  defp queue(st, nil, key, drop?) do
    if drop? and key, do: %{st | q: elem(MgrQueue.drop(st.q, key), 1)}, else: st
  end

  defp queue(st, it, _key, _drop?) do
    if it["needs"] do
      {n, log, recs} = Wakes.record(st.wakes, it["kind"], it["key"], now(st))
      if n > Wakes.budget(), do: Logger.warning(log), else: Logger.info(log)
      arm(%{st | wakes: recs, q: MgrQueue.add(st.q, it)})
    else
      arm(%{st | q: MgrQueue.add(st.q, it)})
    end
  end

  defp resume_cfg(st), do: AutoResume.config(st.o[:auto_resume] || %{})

  defp arm_resume(st) do
    if st.resume_t, do: Process.cancel_timer(st.resume_t)

    case AutoResume.next_due(st.resume) do
      nil -> %{st | resume_t: nil}
      due -> %{st | resume_t: Process.send_after(self(), :auto_resume, max(0, due - now(st)))}
    end
  end

  defp schedule_sweep(st) do
    Process.send_after(self(), :sweep, st.o[:sweep_ms] || 60_000)
    st
  end

  # ------------------------------------------------------------ obligations, stale

  defp overdue(%{root_sid: nil} = st), do: st

  defp overdue(st) do
    v = obl_view(st)

    case Obligations.take_overdue(v, now(st)) do
      {[], _} -> st
      {over, store} ->
        lines = Enum.map(over, &"- #{&1["owner_name"]} waits on you · #{Obligations.age_text(&1["age_s"])} (#{&1["kind"]} #{&1["ref"]}): #{&1["text"]}")
        item = %{"key" => "overdue", "kind" => "ledger", "needs" => true, "at" => Polianka.Root.Text.iso(now(st)),
                 "line" => "Overdue, waiting on you:\n" <> Enum.join(lines, "\n")}
        {_, _, recs} = Wakes.record(st.wakes, "overdue", Enum.map_join(over, ", ", & &1["id"]), now(st))
        %{st | obl: store, wakes: recs, q: MgrQueue.add(st.q, item)} |> save()
    end
  end

  # children.ts 2273-2283: a report satisfies those waiting on the child; for the manager it records or
  # clears the need (an errored report being auto-resumed changes nothing yet).
  defp note_report(st, r) do
    sid = r["session"]
    obl = st.obl || Obligations.new()
    obl = if r["reason"] == "done", do: elem(Obligations.satisfy(obl, sid), 1), else: obl

    obl =
      cond do
        r["retrying"] == true and r["reason"] == "errored" -> obl
        r["reason"] in ["blocked", "errored", "aborted"] or r["next"] == "manager" -> Obligations.note_needs(obl, r, now(st))
        true -> Obligations.clear_needs(obl, sid)
      end

    %{st | obl: obl}
  end

  defp obl_view(st) do
    %{root_sid: st.root_sid, asks: st.view["asks"] || [], actions_queued: st.view["actions_queued"] || [],
      children: st.view["obligation_children"] || [], store: st.obl}
  end

  # o[:proposals] = %{read: {m, f, a} (table -> rows), emit: {m, f, a} (type, node, payload)}: projection
  # reads and event appends run in a task, never in this loop
  defp proposal_sweep(st) do
    case st.o[:proposals] do
      %{read: _, emit: _} = o ->
        me = self()
        seen = Map.keys((st.obl || %{})["surfaced"] || %{})
        o = Map.put(o, :now, now(st))

        run_task(fn ->
          {_, lines} = Polianka.Root.Sweep.run(o, seen)
          kids = obligation_kids(o, st.root_sid)
          if kids, do: put_obligation_children(me, kids)
          Enum.each(lines, &GenServer.call(me, {:surfaced, &1["key"], &1["line"]}, @call_ms))
        end)

        st

      _ -> st
    end
  end

  # C32 (TS children.ts post-turn watchNudge): o[:nudge] = %{intents: f(node), watches: f(node),
  # send: f(sid, text)}; a done turn whose run began a job intent with no watch gets one nudge per run
  defp nudge(st, sid, "done") do
    with %{} = o <- st.o[:nudge], {start, false} <- Map.get(Map.get(st, :runs) || %{}, sid, {0, false}),
         text when is_binary(text) <- safe(fn -> Polianka.Watches.Nudge.text(List.wrap(cb(o.intents, [sid])), List.wrap(cb(o.watches, [sid])), sid, start) end) do
      run_task(fn -> cb(o.send, [sid, text]) end)
      Map.put(st, :runs, Map.put(Map.get(st, :runs) || %{}, sid, {start, true}))
    else
      _ -> st
    end
  end

  defp nudge(st, _sid, _), do: st

  # o[:audit] = %{repo, sessions: {m, f, a} (-> [%{id name write}]), emit: {m, f, a}}: after a turn ends,
  # open the tracked-code audit card (AuditScan) in a task, throttled like TS (10 s)
  # C30 (TS guardrt.ts audit): an unsandboxed session's turn skips the throttle; a throttled one runs
  # once the window ends (one deferred scan) so edits right after another audit are not missed
  defp audit(st, sid, unsandboxed?) do
    a = st.o[:audit]
    last = (st.obl || %{})["audit_at"] || 0
    n = now(st)
    throttle = Polianka.Root.AuditScan.throttle_ms()

    cond do
      is_map(a) and (unsandboxed? or n - last >= throttle) -> audit_now(st, sid, a, n)
      is_map(a) and Map.get(st, :audit_t) == nil ->
        Map.put(st, :audit_t, Process.send_after(self(), {:audit_deferred, sid}, max(0, throttle - (n - last))))
      true -> st
    end
  end

  defp audit_now(st, sid, a, n) do
    me = self()
    root = st.root_sid

    run_task(fn ->
      o = %{repo: a.repo, sessions: cb(a.sessions, []), suspect_sids: [sid], root_sid: root, now: n, emit: a[:emit],
            swap: &GenServer.call(me, {:audit_swap, &1}, @call_ms)}

      case Polianka.Root.AuditScan.scan(o) do
        {:ok, _, nil} -> :ok
        {:ok, _, ask} -> Logger.info("root: audit card #{ask["id"]} for #{inspect(get_in(ask, ["audit", "paths"]))}")
        e -> Logger.info("root: audit scan skipped: #{inspect(e, limit: 5)}")
      end
    end)

    %{st | obl: Map.put(st.obl || %{}, "audit_at", n)}
  end

  defp stale_tick(st) do
    case st.o[:release] do
      %{live: live} = rel ->
        {d, w} = Stale.tick(st.watch, %{now: now(st), live: safe(live), auto: Map.get(rel, :auto, true), gate: rel[:gate] && safe(rel[:gate]) || %{idle: true, why: nil}})
        if d.kind == "relaunch" and rel[:relaunch], do: run_task(fn -> rel.relaunch.(d.live) end)
        save(%{st | watch: w})

      _ -> st
    end
  end

  # ------------------------------------------------------------ view, persistence

  defp view(st, children) do
    Map.merge(
      %{"topic" => %{"name" => st.topic, "title" => st.topic, "settings" => %{}}, "presence" => %{}, "autonomy" => %{},
        "actions" => %{}, "tv" => [], "tasks" => %{}, "ext_version" => "0.1.0", "dir_key" => st.topic,
        "repo" => st.o[:repo] || Path.dirname(st.file)},
      st.view
    )
    |> Map.merge(%{"root_sid" => st.root_sid, "children" => children, "ledger_lines" => st.ledger, "now" => now(st)})
    |> Map.merge(obl_fields(st))
  end

  # R13 (TS root.ts recovery briefing): after a restart one recovery.briefing event on the root session
  # and one polianka.recovery line to the manager listing who waits on whom; nothing to report, no line
  defp recovery(%{root_sid: nil} = st, _clean), do: st

  defp recovery(st, clean?) do
    n = now(st)
    v = obl_view(st)
    owed = Obligations.lines(v, nil, n)
    asks = length(st.view["asks"] || [])
    # G40/B85 (TS root.ts recovery triage): close harmless/stale in-doubt intents, wake live owners to
    # settle theirs, hand the rest to the manager; nothing is addressed to Lili
    plan = Polianka.Intents.Triage.plan(Enum.filter(st.view["intents"] || st.view["in_doubt"] || [], &is_map/1), &intent_owner(st, &1), n)
    if e = st.o[:emit] do
      for {type, node, payload} <- plan.events,
          do: (try do cb(e, [type, node || st.root_sid, payload]) catch k, x -> Logger.warning("root #{st.topic}: #{type} #{k} #{inspect(x, limit: 5)}") end)
    end
    st = Enum.reduce(plan.wakes, st, fn {node, text}, st -> deliver_async(st, {:resume, node}, node, text, "follow_up") end)
    intents = length(plan.events)
    pend = length(st.q.pending) + length(st.q.inflight)
    for_mgr =
      ([if(asks > 0, do: "#{asks} open ask#{if asks == 1, do: "", else: "s"} still wait for an answer."),
        if(plan.closed != [], do: "Closed as unknown: " <> Enum.join(plan.closed, "; ") <> "."),
        if(plan.handed != [], do: "Owners asked to settle: " <> Enum.join(plan.handed, "; ") <> ".")] ++
       plan.for_manager ++ [if(st.held != [], do: "The root is on hold.")]) |> Enum.reject(&is_nil/1)
    bits = [if(pend > 0, do: "#{pend} manager message#{if pend == 1, do: "", else: "s"} re-queued")] |> Enum.reject(&is_nil/1)
    hm = n |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601() |> String.slice(11, 5)
    header = "**Recovery — restarted #{hm}Z#{if clean?, do: "", else: " after an unclean exit"}#{Enum.map_join(bits, "", &" · #{&1}")}.**"
    mgr? = owed != [] or for_mgr != []
    md = Enum.join([header] ++ if(owed != [], do: [""] ++ owed, else: []) ++ if(for_mgr != [], do: ["", "For the manager:"] ++ Enum.map(for_mgr, &"- #{&1}"), else: []), "\n")
    payload = %{"briefing_md" => md, "generated_at" => Polianka.Root.Text.iso(n), "clean_shutdown" => clean?, "resumes_require_choice" => false,
                "waits" => Obligations.list(v, n), "open_asks" => asks, "in_doubt" => intents, "requeued" => pend, "checklist_ask" => nil}
    if e = st.o[:emit], do: (try do cb(e, ["recovery.briefing", st.root_sid, payload]) catch k, x -> Logger.warning("root #{st.topic}: recovery.briefing #{k} #{inspect(x, limit: 5)}") end)
    if mgr? or bits != [],
      do: %{st | q: MgrQueue.add(st.q, %{"key" => "recovery", "kind" => "recovery", "needs" => false, "at" => Polianka.Root.Text.iso(n), "line" => "[polianka.recovery]\n" <> md})},
      else: st
  end

  defp intent_owner(st, node) do
    cond do
      node == nil -> nil
      node == st.root_sid -> %{"name" => "manager", "state" => "manager"}
      true ->
        case Enum.find(st.view["obligation_children"] || [], &(get_in(&1, ["s", "id"]) == node)) do
          %{"s" => s} ->
            state = if Polianka.Intents.Triage.session_action(s) == :none, do: "done", else: "live"
            %{"name" => s["name"] || node, "state" => state}
          _ -> nil
        end
    end
  end

  # TS root.ts: who waits on whom (recovery briefing / compaction refresh) and the manager's waiting_on
  defp obl_fields(%{root_sid: nil}), do: %{}

  defp obl_fields(st) do
    v = obl_view(st)
    n = now(st)
    %{"obligations" => Obligations.list(v, n), "obligation_lines" => Obligations.lines(v, nil, n),
      "manager_waiting_on" => Obligations.for_session(v, st.root_sid, n)}
  end

  defp save(st, clean \\ false) do
    data = %{
      "clean" => clean,
      "root_sid" => st.root_sid, "pending" => st.q.pending, "inflight" => st.q.inflight, "wakes" => st.wakes,
      "obligations" => st.obl, "ledger_lines" => st.ledger, "view" => st.view, "held" => st.held,
      "stale_attempts" => st.watch.attempts, "resume" => st.resume
    }

    # encode here (cheap), write off the call path: a newer save replaces a pending one
    w = st.wr || Latest.new(st.file, st.topic)
    %{st | wr: Latest.put(w, JSON.encode!(data))}
  end

  defp load(file) do
    with {:ok, b} <- File.read(file), {:ok, m} when is_map(m) <- JSON.decode(b), do: m, else: (_ -> %{})
  end

  defp ready?(st), do: (f = st.o[:ready]) == nil or safe(f) == true
  # R13: presence no longer changes anything; every sweep converts asks open for 10 min
  defp late_conversion(st, _old, _new), do: st

  defp late_sweep(st), do: run_late(st, %{})

  defp run_late(st, presence) do
    case st.o[:proposals] do
      %{read: r, emit: e} ->
        forced = match?(%{"state" => "away"}, presence["forced"])
        n = now(st)
        me = self()
        # ids handed to a conversion task: a sweep before its events are readable must not convert twice
        done = (Map.get(st, :late_done) || MapSet.new())

        run_task(fn ->
          asks = Enum.reject(List.wrap(cb(r, ["asks"])), &(is_map(&1) and MapSet.member?(done, &1["id"])))
          plan = Polianka.Root.LateConversion.plan(asks, forced: forced, now: n)
          # marked before the events are written: a sweep that runs meanwhile must not convert them again
          send(me, {:late_done, for({"ask.answered", _, pl} <- plan.events, do: pl["ask"])})
          for {t, node, pl} <- plan.events, do: cb(e, [t, node, pl])
          for {sid, text} <- plan.delivers, do: send(me, {:late_deliver, sid, text})
        end)

        st

      _ -> st
    end
  end


  defp now(st), do: (st.o[:now] || fn -> System.os_time(:millisecond) end).()
  defp safe(f), do: (try do f.() catch _, _ -> nil end)

  # callbacks are funs or {mod, fun, extra_args} (extra args first): an MFA survives hot loads of the
  # module that built it, a closure held in this long-lived state does not (its code gets purged)
  defp cb({m, f, a}, args), do: apply(m, f, a ++ args)
  defp cb(f, args) when is_function(f), do: apply(f, args)

  @doc false
  def no_deliver(_sid, _text, _how), do: {:error, :no_deliver}

  defp run_task(f) do
    Task.Supervisor.start_child(Polianka.Tasks, fn -> try do f.() catch k, e -> Logger.warning("root task #{k}: #{inspect(e, limit: 5)}") end end)
  end

  # the manager resumes through its queue, so held (and new) items ride in the same turn
  defp resume_one(st, sid, s) when sid == st.root_sid do
    it = %{"key" => "resume:#{sid}", "kind" => "line", "needs" => false, "at" => Polianka.Root.Text.iso(now(st)),
           "line" => AutoResume.text(s["label"]), "item" => %{}}
    {_, st} = %{st | q: MgrQueue.add(st.q, it)} |> release() |> do_flush(true)
    st
  end

  defp resume_one(st, sid, s), do: deliver_async(st, {:resume, sid}, sid, AutoResume.text(s["label"]), "follow_up")

  # the hold lives in the persisted resume map (hot-load safe: no new struct field)
  @hold "#hold"
  # the hold expires (hold_ms, default 2 min) so a turn that fails for good still gets its batch, once
  defp hold(st) do
    ms = st.o[:hold_ms] || 120_000
    Process.send_after(self(), :flush, ms + 5)
    %{st | resume: Map.put(st.resume, @hold, %{"hold" => true, "until" => now(st) + ms})}
  end
  defp release(st), do: %{st | resume: Map.delete(st.resume, @hold)}
  @doc false
  def held?(st) do
    case (st.resume || %{})[@hold] do
      %{"until" => u} when is_integer(u) -> u > now(st)
      nil -> false
      _ -> true
    end
  end


  @doc false
  # pure: fold committed events into the obligations store
  def obl_from_events(obl, root, evs, now) do
    Enum.reduce(evs, obl, fn ev, obl ->
      p = ev["payload"] || %{}
      case {ev["type"], is_binary(p["from"]), is_list(p["waiting_on"])} do
        {"input.received", true, _} ->
          cond do
            p["node"] == root and p["from"] != root and p["reason"] in [nil, "message", "blocked"] ->
              Obligations.note_message(obl, p["from"], to_string(p["text"] || ""), now)
            p["from"] == root and is_binary(p["node"]) and p["node"] != root ->
              obl |> Obligations.answered(p["node"]) |> Obligations.unwait(p["node"], root) |> Obligations.unwait(p["node"], "manager")
            true -> obl
          end
        {"session.status", _, true} ->
          sid = p["node"] || ev["node"]
          ids = Enum.flat_map(p["waiting_on"], fn
            t when is_binary(t) -> [t]
            %{"id" => t} when is_binary(t) -> [t]
            %{"session" => t} when is_binary(t) -> [t]
            _ -> []
          end)
          if is_binary(sid), do: Obligations.declare_waiting(obl, sid, ids, now), else: obl
        {t, _, _} when t in ["session.stopped", "session.completed", "session.archived"] ->
          sid = p["node"] || ev["node"]
          if is_binary(sid), do: Obligations.forget(obl, sid), else: obl
        _ -> obl
      end
    end)
  end

  @doc false
  # R8: committed ledger.appended events become ledger lines (fed to the manager prompt card)
  def ledger_from_events(lines, evs) do
    new =
      Enum.flat_map(evs, fn ev ->
        case {ev["type"], ev["payload"]} do
          {"ledger.appended", %{"kind" => "entry", "entry" => %{"id" => _} = e}} -> [Map.put(e, "kind", "entry")]
          {"ledger.appended", %{"kind" => "status", "status" => %{"target" => _} = s}} -> [Map.put(s, "kind", "status")]
          _ -> []
        end
      end)
    if new == [], do: lines, else: lines |> Polianka.Root.Ledger.merge_lines(new) |> Polianka.Root.Ledger.refold_lines(500)
  end

  # R22 (root.ts notifyOverride): Lili superseded an assumption -> tell the session that made it
  defp notify_overrides(st, old, evs) do
    Enum.reduce(evs, st, fn
      %{"type" => "ledger.appended", "payload" => %{"kind" => "entry", "entry" => %{"supersedes" => lid} = e}}, st when is_binary(lid) ->
        case Enum.find(old, &(&1["id"] == lid and &1["type"] == "assumption")) do
          nil -> st
          # a steer: the change reaches the session at its next step, not after its turn (Lili 11-23)
          a -> deliver_async(st, {:answer, "override #{lid}"}, override_owner(a, st.root_sid), override_text(a, e), "steer")
        end

      _, st ->
        st
    end)
  end

  defp override_owner(a, root) do
    get_in(a, ["by", "node"]) || get_in(a, ["source", "node"]) ||
      Enum.find_value(List.wrap(a["links"]), &(&1["kind"] == "session" && &1["ref"])) || root
  end

  @doc false
  def override_text(a, e) do
    note = get_in(e, ["fields", "note"])
    mw = get_in(a, ["fields", "meanwhile"])
    txt = a["text"] || ""
    txt = if String.length(txt) > 120, do: String.slice(txt, 0, 119) <> "…", else: txt

    Enum.join([
      ~s|[polianka override] Lili overrode your assumption #{a["id"]} ("#{txt}").|,
      "Decision now (#{e["id"]}): #{e["text"]}.#{if note, do: ~s| Her note: "#{note}"|, else: ""}",
      "#{if mw, do: ~s|You noted meanwhile: "#{mw}". |, else: ""}Stop or redo work that depended on it, then say what you changed. Don't argue or re-ask unless you have new evidence."
    ], "\n")
  end

  defp follow_events(st) do
    unless Process.get(:obl_followed) do
      if Polianka.Locality.core_pubsub?() && Polianka.PubSubSafe.subscribe(Polianka.EventStore.events_channel()) == :ok,
        do: Process.put(:obl_followed, true)
    end
    st
  end

  defp obligation_kids(%{read: read}, root) do
    case cb_call(read, ["sessions"]) do
      rows when is_list(rows) ->
        rows |> Enum.filter(&(is_map(&1) and &1["id"] != root and &1["status"] not in ["complete", "stopped", "killed"]))
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp cb_call({m, f, a}, args), do: apply(m, f, a ++ args)
  defp cb_call(fun, args) when is_function(fun), do: apply(fun, args)


  @doc false
  def clean_reason?(r), do: r in [:normal, :shutdown] or match?({:shutdown, _}, r)
end
