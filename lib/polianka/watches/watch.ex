defmodule Polianka.Watches.Watch do
  @moduledoc """
  One armed watch (the per-watch half of ext/src/watch/watches.ts): runs its check on a timer, applies
  fail_when/done_when, progress, stall, idle, near-limit and expiry rules, and ends itself. Talks to
  `Polianka.Watches.Hub` for guard accounting, the parallel budget and wake batching.
  """
  use GenServer, restart: :temporary
  alias Polianka.Watches.{Core, Step}

  @vsn 3

  # vsn 3: struct (vsn 2 was a plain map; `scope` and `good_scope` were set by the first probe)
  defmodule State do
    @moduledoc false
    @enforce_keys [:w, :hub, :cfg]
    defstruct [:w, :hub, :cfg, first: false, last: nil, probe: nil, waiters: [], tref: nil, scope: nil, good_scope: nil]
  end

  # a runtime that does not answer in time keeps the last good owner scope for this long (Lili 02:52Z)
  @scope_reuse_ms 10 * 60 * 1000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    st = %State{w: opts[:w], hub: opts[:hub], cfg: opts[:cfg], first: Keyword.get(opts, :first_check, false)}
    {:ok, if(st.first, do: st, else: schedule(st))}
  end

  defp now(st), do: st.cfg.now.()

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  # the Hub is addressed by name (it may restart); a slow or restarting Hub must not kill the watch
  defp hub_call(st, msg, default) do
    GenServer.call(st.hub, msg, Polianka.Config.get(:watch_hub_ms))
  catch
    :exit, _ -> default
  end

  # a timed-out :acquire may still be granted later: give that slot back (casts after the call stay ordered)
  defp acquire1(st) do
    GenServer.call(st.hub, :acquire, Polianka.Config.get(:watch_hub_ms))
  catch
    :exit, _ ->
      GenServer.cast(st.hub, {:release, self()})
      false
  end

  # a watch paused with its topic (archived) keeps its record and heartbeat, but schedules no check
  defp schedule(%{w: %{"paused_by" => by}} = st) when not is_nil(by) do
    if st.tref, do: Process.cancel_timer(st.tref)
    GenServer.cast(st.hub, {:beat, self(), st.w})
    %{st | tref: nil}
  end

  defp schedule(st) do
    if st.tref, do: Process.cancel_timer(st.tref)
    d = max(0, (st.w["checks"]["next_at"] || now(st)) - now(st))
    # heartbeat: the Hub keeps the latest state to restart this watch if it crashes or stops checking
    GenServer.cast(st.hub, {:beat, self(), st.w})
    %{st | tref: Process.send_after(self(), :check, d)}
  end

  # the probe (the shell check and its observations) runs in a task, so the watch answers :get, :edit and
  # :unregister while a slow check runs (hub_watches no longer drops busy watches)
  defp try_probe(%{probe: p} = st, _retry) when p != nil, do: st

  defp try_probe(st, retry) do
    if acquire1(st) do
      %{st | probe: Task.async(fn -> probe(st) end)}
    else
      Process.send_after(self(), retry, if(retry == :check, do: 1000, else: 200))
      st
    end
  end

  defp probe(st) do
    {sc, scope_note, good, reuse} = resolve_scope(st)
    st = Map.put(st, :scope, sc)
    roots = if is_map(sc), do: sc[:roots], else: if(st.cfg.sandboxed, do: nil, else: :any)
    w = Core.vet_log(st.w, roots, st.w["spec"]["cwd"])
    # the quiet note of a reused scope lives in alerts.scope (nil once the owner's scope is read again)
    w = Map.update(w, "alerts", %{"scope" => scope_note}, &Map.put(&1, "scope", scope_note))
    st = %{st | w: w}
    s = w["spec"]
    r = run_cmd(st, s["check"], round(s["timeout"] * 1000))
    t = now(st)
    obs = Enum.reduce(Step.wants(w, r, t), %{result: r}, fn x, o -> Map.put(o, x, observe(st, x)) end)
    {Map.take(w, ["log", "alerts"]), obs, %{good: good, reuse: reuse}}
  end

  # the probe's result: apply the pure transition here, answer check_now callers, then reschedule or stop
  defp probed(st, {wlog, obs, %{good: good, reuse: reuse}}) do
    GenServer.cast(st.hub, {:release, self()})
    t = now(st)
    prev = get_in(st.w, ["alerts", "scope"])
    {w, fx} = Step.run(Map.merge(st.w, wlog), obs, t)
    # each reuse is logged in the feed, and the quiet note is stored on the record (also when it clears)
    if reuse || get_in(w, ["alerts", "scope"]) != prev do
      st.cfg.emit.(
        "watch.registered",
        w["owner"],
        w,
        reuse &&
          "watch #{w["name"]}: owner scope reused (#{reuse.why}); the check ran in the scope read at #{Core.iso(reuse.since)}"
      )
    end

    st = apply_effects(Map.put(%{st | w: w, last: obs.result, probe: nil}, :good_scope, good), fx, t)
    for f <- st.waiters, do: GenServer.reply(f, {:ok, st.w, st.last})
    st = %{st | waiters: [], first: false}
    if st.w["state"] == "armed", do: {:noreply, schedule(st)}, else: {:stop, :normal, st}
  end

  @impl true
  def handle_call(:get, _f, st), do: {:reply, st.w, st}

  def handle_call(:last_result, _f, st), do: {:reply, st.last, st}

  def handle_call({:unregister, reason, by}, _f, st) do
    w = remove(st, reason, by)
    {:stop, :normal, {:ok, w}, %{st | w: w}}
  end

  def handle_call({:edit, changes, by}, _f, st) do
    allowed = ~w(every timeout stalled_when idle_when max_runtime wake)
    ch = Core.stringify(changes) |> Map.take(allowed)

    try do
      spec = Core.normalize(Map.merge(st.w["spec"], ch), min_every: st.cfg.min_every)

      w =
        st.w
        |> Map.put("spec", spec)
        |> Map.update("edits", [], &(&1 ++ [%{"at" => Core.iso(now(st)), "by" => by, "keys" => Map.keys(ch)}]))
        |> put_in(["checks", "interval_s"], spec["every"])
        |> Map.put("updated_at", Core.iso(now(st)))

      st.cfg.emit.("watch.registered", w["owner"], w, nil)
      {:reply, {:ok, w}, %{st | w: w}}
    rescue
      e in ArgumentError -> {:reply, {:error, e.message}, st}
    end
  end

  # a paused watch answers with its last result and runs no check
  def handle_call(:check_now, _f, %{w: %{"paused_by" => by}} = st) when not is_nil(by),
    do: {:reply, {:ok, st.w, st.last}, st}

  def handle_call(:check_now, f, st), do: {:noreply, try_probe(%{st | waiters: st.waiters ++ [f]}, :check_now)}

  defp remove(st, reason, by) do
    w = finish(st.w, "removed", reason, now(st))

    st.cfg.emit.(
      "watch.removed",
      w["owner"],
      %{"watch" => w["id"], "reason" => reason, "by" => by},
      "watch #{w["name"]} removed"
    )

    GenServer.cast(st.hub, {:untrack, w["id"]})
    w
  end

  @impl true
  def handle_cast({:owner_ended, why}, st) do
    if st.w["spec"]["on_owner_end"] == "keep" or st.w["state"] != "armed",
      do: {:noreply, st},
      else: {:stop, :normal, %{st | w: remove(st, "owner session #{why}", "system")}}
  end

  # topic pause (archive): the record gets paused_by and is re-announced, so a restart restores it paused
  def handle_cast({:pause, why}, st) do
    w = st.w |> Map.put("paused_by", why) |> Map.put("paused_at", Core.iso(now(st)))
    st.cfg.emit.("watch.registered", w["owner"], w, nil)
    {:noreply, schedule(%{st | w: w})}
  end

  def handle_cast(:resume, st) do
    w = Map.drop(st.w, ["paused_by", "paused_at"])
    # the check clock stood still while paused: check now, not at a next_at that is long past (which the
    # hub would take for a missed heartbeat)
    w = if is_map(w["checks"]), do: put_in(w, ["checks", "next_at"], now(st)), else: w
    st.cfg.emit.("watch.registered", w["owner"], w, nil)
    {:noreply, schedule(%{st | w: w})}
  end

  # resume only what this reason paused: an attach must not lift an archive pause
  def handle_cast({:resume, why}, %{w: %{"paused_by" => why}} = st), do: handle_cast(:resume, st)
  def handle_cast({:resume, _why}, st), do: {:noreply, st}

  @impl true
  def handle_info(:check, st), do: {:noreply, try_probe(%{st | tref: nil}, :check)}
  def handle_info(:check_now, st), do: {:noreply, if(st.waiters != [], do: try_probe(st, :check_now), else: st)}

  def handle_info({ref, res}, %{probe: %Task{ref: ref}} = st),
    do:
      (
        Process.demonitor(ref, [:flush])
        probed(st, res)
      )

  # the hub delivered the legacy held wakes of this watch: the registered row no longer carries them
  def handle_info(:reannounce, st) do
    w = Map.delete(st.w, "held_wakes")
    st.cfg.emit.("watch.registered", w["owner"], w, nil)
    {:noreply, %{st | w: w}}
  end

  def handle_info({:reowned, w}, st) do
    keep = Map.take(w, ["owner", "owner_history"])
    {:noreply, %{st | w: st.w |> Map.merge(keep) |> put_in(["spec", "owner"], w["owner"])}}
  end

  def handle_info(_, st), do: {:noreply, st}

  @impl true
  def terminate(_why, %{probe: %Task{} = t}), do: Task.shutdown(t, :brutal_kill)
  def terminate(_why, _st), do: :ok

  # ------------------------------------------------------------------ the check

  defp env(w), do: [{"POLIANKA_WATCH_ID", w["id"]}, {"POLIANKA_WATCH_NAME", w["name"]}]

  # the owning session's scope for this check: %{sandbox, roots}, {:error, why} when it is unknown, or
  # {:timeout, why} when its runtime did not answer in time (the last good scope may be reused, see resolve_scope/1)
  defp scope(st) do
    f = Map.get(st.cfg, :scope_of, &Polianka.Watches.open_scope/1)

    case f.(st.w["owner"]) do
      {:ok, %{} = sc} -> sc
      %{} = sc -> sc
      {:error, why} -> {:error, why}
      {:timeout, why} -> {:timeout, why}
      nil -> {:error, "the owner session is unknown"}
    end
  catch
    kind, reason -> {:error, "the owner lookup #{kind}: #{Core.truncate(inspect(reason), 160)}"}
  end

  # the owner's scope for one check. A runtime that does not answer in time reuses the last good scope for up to
  # 10 min (each reuse is logged and shown as a quiet note); after that, or with no good scope read before, the
  # check is refused with the reason. Any other error is never reused. Returns {scope, note, good_scope, reuse}.
  defp resolve_scope(st) do
    t = now(st)
    good = Map.get(st, :good_scope)

    case scope(st) do
      %{} = sc ->
        {sc, nil, {sc, t}, nil}

      {:timeout, why} when good != nil ->
        {sc, at} = good

        if t - at <= @scope_reuse_ms do
          note = %{
            "note" => "scope reused: #{why}. Checks run in the scope read at #{Core.iso(at)}, for up to 10 min.",
            "since" => Core.iso(at)
          }

          {sc, note, good, %{why: why, since: at}}
        else
          {{:error, "#{why}; the last good scope is over 10 min old"}, nil, good, nil}
        end

      {:timeout, why} ->
        {{:error, "#{why}; no scope was read before to reuse"}, nil, good, nil}

      {:error, _} = e ->
        {e, nil, good, nil}
    end
  end

  defp refused(why), do: %{exit: nil, stdout: "", stderr: "check not run: #{why}\n", ms: 0, error: true}

  # bug review HIGH: a check of a sandboxed session runs inside that session's sandbox; fail closed when the
  # hub sandboxes sessions and the owner's sandbox can't be resolved or built
  defp run_cmd(st, cmd, timeout_ms) do
    cwd = st.w["spec"]["cwd"]

    # a job watch (kind job) is the hub's own fixed `bjobs` check: it runs hub-side under the check
    # profile (read-only root), not in the session's sandbox where the LSF commands are blocked;
    # only that exact command (a size_cmd or any other check still runs in the session's sandbox)
    case if(st.w["spec"]["kind"] == "job" and cmd == st.w["spec"]["check"], do: :hub, else: st.scope) do
      :hub ->
        if st.cfg.sandboxed,
          do:
            Map.get(st.cfg, :run_sandboxed, &Polianka.Watches.Runner.run/5).(cmd, cwd, timeout_ms, env(st.w),
              sandbox: true
            ),
          else: st.cfg.run.(cmd, cwd, timeout_ms, env(st.w))

      %{sandbox: inp} when is_map(inp) ->
        case Polianka.Watches.Runner.sandbox_argv(inp, cmd, cwd) do
          {:ok, argv} ->
            run5 = Map.get(st.cfg, :run_sandboxed, &Polianka.Watches.Runner.run/5)
            run5.(cmd, cwd, timeout_ms, env(st.w), argv: argv)

          {:error, why} ->
            refused("the owner's sandbox could not be built (#{why})")
        end

      %{} ->
        st.cfg.run.(cmd, cwd, timeout_ms, env(st.w))

      {:error, why} ->
        if st.cfg.sandboxed,
          do: refused("the owner's sandbox is unknown: #{why}"),
          else: st.cfg.run.(cmd, cwd, timeout_ms, env(st.w))

      nil ->
        if st.cfg.sandboxed,
          do: refused("the owner's sandbox is unknown (no scope was resolved)"),
          else: st.cfg.run.(cmd, cwd, timeout_ms, env(st.w))
    end
  end

  # the extra observations a check may need (Step.wants): the log size for stalled_when, the idle metric
  defp observe(st, :size) do
    sw = st.w["spec"]["stalled_when"]

    cond do
      is_binary(sw["size_cmd"]) ->
        r = run_cmd(st, sw["size_cmd"], 30_000)

        case Integer.parse(String.trim(r.stdout)) do
          {n, _} -> n
          _ -> nil
        end

      p = Core.log_file(st.w) ->
        case File.stat(p) do
          {:ok, %{size: n}} -> n
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp observe(st, :idle), do: run_cmd(st, st.w["spec"]["idle_when"]["cmd"], 30_000)

  defp apply_effects(st, fx, t) do
    Enum.reduce(fx, st, fn
      {:recovered}, st ->
        w = st.w

        st.cfg.emit.(
          "watch.event",
          w["owner"],
          %{"watch" => w["id"], "kind" => "recovered", "digest" => nil, "pct" => nil, "eta" => nil},
          "watch #{w["name"]}: check recovered"
        )

        st

      {:progress, p, tk}, st ->
        st.cfg.emit.("watch.event", st.w["owner"], p, tk)
        st

      {:event, kind, r, trigger}, st ->
        event(st, kind, r, trigger, t)

      {:end, state, r, trigger}, st ->
        end_watch(st, state, r, trigger, t)
    end)
  end

  defp end_watch(st, state, r, trigger, t) do
    trigger = hub_call(st, {:end_guard, st.w, state, r, trigger}, trigger)
    w = finish(st.w, state, trigger, t)
    st = event(%{st | w: w}, state, r, trigger, t)
    GenServer.cast(st.hub, {:untrack, w["id"]})
    st
  end

  defp finish(w, state, reason, t),
    do:
      Map.merge(w, %{"state" => state, "ended_at" => Core.iso(t), "end_reason" => reason, "updated_at" => Core.iso(t)})

  defp event(st, kind, r, trigger, t) do
    w = st.w
    owner_name = st.cfg.owner_name.(w["owner"])
    d = Core.digest(w, kind, r, trigger, t, owner_name)
    w = Map.merge(w, %{"last_digest" => d, "last_event" => %{"kind" => kind, "at" => Core.iso(t)}})
    pg = w["progress"]
    # the wake rides on the same event as the transition (outbox row in the projection), so a restart between
    # the two cannot lose it; the hub marks it delivered or held
    wid = if kind in (w["spec"]["wake_on"] || []), do: "#{w["id"]}:#{kind}:#{t}"
    p = %{"watch" => w["id"], "kind" => kind, "digest" => d, "pct" => pg["pct"], "eta" => pg["eta"]}
    p = if wid, do: Map.put(p, "wake", wid), else: p
    st.cfg.emit.("watch.event", w["owner"], p, "watch #{w["name"]}: #{kind} — #{trigger}")
    if wid, do: GenServer.cast(st.hub, {:queue_wake, w, kind, d, self(), wid})
    %{st | w: w}
  end
end
