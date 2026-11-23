defmodule Polianka.Watches.Watch do
  @moduledoc """
  One armed watch (the per-watch half of ext/src/watch/watches.ts): runs its check on a timer, applies
  fail_when/done_when, progress, stall, idle, near-limit and expiry rules, and ends itself. Talks to
  `Polianka.Watches.Hub` for guard accounting, the parallel budget and wake batching.
  """
  use GenServer, restart: :temporary
  alias Polianka.Watches.Core

  @vsn 1
  @hub_timeout 15_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    st = %{w: opts[:w], hub: opts[:hub], cfg: opts[:cfg], first: Keyword.get(opts, :first_check, false), last: nil}
    unless st.first, do: schedule(st)
    {:ok, st}
  end

  defp now(st), do: st.cfg.now.()

  @impl true
  def code_change(_old, st, _extra), do: {:ok, Map.merge(%{first: false, last: nil}, st)}

  # the Hub is addressed by name (it may restart); a slow or restarting Hub must not kill the watch
  defp hub_call(st, msg, default) do
    GenServer.call(st.hub, msg, @hub_timeout)
  catch
    :exit, _ -> default
  end

  # a timed-out :acquire may still be granted later: give that slot back (casts after the call stay ordered)
  defp acquire1(st) do
    GenServer.call(st.hub, :acquire, @hub_timeout)
  catch
    :exit, _ -> (GenServer.cast(st.hub, {:release, self()}); false)
  end

  # take a slot of the topic's parallel-check budget, waiting for one (up to ~1 min) when called synchronously
  defp acquire(st, tries \\ 0) do
    cond do
      acquire1(st) -> true
      tries >= 300 -> false
      true -> (Process.sleep(200); acquire(st, tries + 1))
    end
  end

  defp checked(st) do
    if acquire(st) do
      try do
        do_check(st)
      after
        GenServer.cast(st.hub, {:release, self()})
      end
    else
      st
    end
  end

  defp schedule(st) do
    d = max(0, (st.w["checks"]["next_at"] || now(st)) - now(st))
    Process.send_after(self(), :check, d)
    # heartbeat: the Hub keeps the latest state to restart this watch if it crashes or stops checking
    GenServer.cast(st.hub, {:beat, self(), st.w})
  end

  @impl true
  def handle_call(:get, _f, st), do: {:reply, st.w, st}

  def handle_call(:last_result, _f, st), do: {:reply, st.last, st}

  def handle_call({:unregister, reason, by}, _f, st) do
    w = remove(st, reason, by)
    {:stop, :normal, {:ok, w}, %{st | w: w}}
  end

  defp remove(st, reason, by) do
    w = finish(st.w, "removed", reason, now(st))
    st.cfg.emit.("watch.removed", w["owner"], %{"watch" => w["id"], "reason" => reason, "by" => by}, "watch #{w["name"]} removed")
    GenServer.cast(st.hub, {:untrack, w["id"]})
    w
  end

  @impl true
  def handle_cast({:owner_ended, why}, st) do
    if st.w["spec"]["on_owner_end"] == "keep" or st.w["state"] != "armed",
      do: {:noreply, st},
      else: {:stop, :normal, %{st | w: remove(st, "owner session #{why}", "system")}}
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

  def handle_call(:check_now, _f, st) do
    st = checked(st)
    if st.first and st.w["state"] == "armed", do: schedule(st)
    st = %{st | first: false}
    if st.w["state"] == "armed", do: {:reply, {:ok, st.w, st.last}, st}, else: {:stop, :normal, {:ok, st.w, st.last}, st}
  end

  @impl true
  def handle_info(:check, st) do
    if acquire1(st) do
      st =
        try do
          do_check(st)
        after
          GenServer.cast(st.hub, {:release, self()})
        end

      if st.w["state"] == "armed", do: (schedule(st); {:noreply, st}), else: {:stop, :normal, st}
    else
      Process.send_after(self(), :check, 1000)
      {:noreply, st}
    end
  end

  def handle_info({:held_wakes, list}, st) do
    w = Map.put(st.w, "held_wakes", list)
    st.cfg.emit.("watch.registered", w["owner"], w, nil)
    {:noreply, %{st | w: w}}
  end

  def handle_info({:reowned, w}, st) do
    keep = Map.take(w, ["owner", "owner_history"])
    {:noreply, %{st | w: st.w |> Map.merge(keep) |> put_in(["spec", "owner"], w["owner"])}}
  end

  def handle_info(_, st), do: {:noreply, st}

  # ------------------------------------------------------------------ the check

  defp env(w), do: [{"POLIANKA_WATCH_ID", w["id"]}, {"POLIANKA_WATCH_NAME", w["name"]}]

  # the owning session's scope for this check: %{sandbox, roots} | nil (unknown)
  defp scope(st) do
    f = Map.get(st.cfg, :scope_of, &Polianka.Watches.open_scope/1)
    f.(st.w["owner"])
  catch
    _, _ -> nil
  end

  defp refused(why), do: %{exit: nil, stdout: "", stderr: "check not run: #{why}\n", ms: 0, error: true}

  # bug review HIGH: a check of a sandboxed session runs inside that session's sandbox; fail closed when the
  # hub sandboxes sessions and the owner's sandbox can't be resolved or built
  defp run_cmd(st, cmd, timeout_ms) do
    cwd = st.w["spec"]["cwd"]

    case st.scope do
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

      nil ->
        if st.cfg.sandboxed,
          do: refused("the owner's sandbox is unknown (session not found)"),
          else: st.cfg.run.(cmd, cwd, timeout_ms, env(st.w))
    end
  end

  defp do_check(st) do
    sc = scope(st)
    st = Map.put(st, :scope, sc)
    roots = if sc, do: sc[:roots], else: if(st.cfg.sandboxed, do: nil, else: :any)
    st = %{st | w: Core.vet_log(st.w, roots, st.w["spec"]["cwd"])}
    w = st.w
    t0 = now(st)
    s = w["spec"]
    r = run_cmd(st, s["check"], round(s["timeout"] * 1000))
    t = now(st)
    c = w["checks"]

    c =
      Map.merge(c, %{
        "count" => c["count"] + 1,
        "last_at" => Core.iso(t),
        "last_exit" => r.exit,
        "last_ms" => r.ms,
        "last_excerpt" => Core.truncate(Core.clean(String.trim("#{r.stdout}#{r.stderr}")) |> String.split("\n") |> List.last() |> to_string(), 160)
      })

    w = %{w | "checks" => c, "updated_at" => Core.iso(t)}
    st = %{st | w: w, last: r}
    _ = t0

    cond do
      r.error -> on_error(st, r, t)
      true -> on_ok(st, r, t)
    end
  end

  defp next_at(w, t, s), do: put_in(w, ["checks", "next_at"], t + round(s * 1000))

  defp on_error(st, r, t) do
    w = st.w
    e = w["alerts"]["error"]
    backoff = min(900, max(w["spec"]["every"], (w["checks"]["backoff_s"] || 0) * 2))
    e = %{e | "consecutive" => e["consecutive"] + 1, "since" => e["since"] || Core.iso(t)}
    w = w |> put_in(["alerts", "error"], e) |> put_in(["checks", "backoff_s"], backoff) |> next_at(t, backoff)
    st = %{st | w: w}

    st =
      if e["consecutive"] >= 3 and e["alerted_at"] == nil do
        st = put_in(st.w["alerts"]["error"]["alerted_at"], Core.iso(t))
        event(st, "error", r, "check failed to run #{e["consecutive"]} times: #{Core.truncate(String.trim(r.stderr), 120)}", t)
      else
        st
      end

    # A check that keeps erroring must still expire at max_runtime (TS 24c06ab).
    check_limits(st, t)
  end

  defp on_ok(st, r, t) do
    w = st.w
    st =
      if w["alerts"]["error"]["alerted_at"] do
        st.cfg.emit.("watch.event", w["owner"], %{"watch" => w["id"], "kind" => "recovered", "digest" => nil, "pct" => nil, "eta" => nil}, "watch #{w["name"]}: check recovered")
        st
      else
        st
      end

    w = st.w |> put_in(["alerts", "error"], Core.fresh_alerts()["error"]) |> put_in(["checks", "backoff_s"], 0) |> next_at(t, st.w["spec"]["every"])
    {w, prog} = Core.update_progress(w, r, t)
    if prog, do: (({p, tk} = prog); st.cfg.emit.("watch.event", w["owner"], p, tk))
    st = %{st | w: w}

    cond do
      why = Core.cond_matches(w["spec"]["fail_when"], r) -> end_watch(st, "failed", r, why, t)
      why = Core.cond_matches(w["spec"]["done_when"], r) -> end_watch(st, "done", r, why, t)
      true -> st |> check_stall(t) |> check_idle(t) |> check_limits(t)
    end
  end

  defp check_stall(st, t) do
    sw = st.w["spec"]["stalled_when"]

    if is_map(sw) do
      size =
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

      log = st.w["log"]
      w = st.w

      w =
        if size != nil and size != log["size"],
          do: w |> put_in(["log"], %{log | "size" => size, "grew_at" => Core.iso(t)}) |> put_in(["alerts", "stalled"], %{"active" => false, "since" => nil, "alerted_at" => nil}),
          else: w

      st = %{st | w: w}
      grew = Core.parse_iso(w["log"]["grew_at"]) || t
      a = w["alerts"]["stalled"]
      realert = (sw["realert_after"] || 7200) * 1000

      if t - grew >= sw["no_log_growth"] * 1000 and (a["alerted_at"] == nil or t - Core.parse_iso(a["alerted_at"]) >= realert) do
        st = put_in(st.w["alerts"]["stalled"], %{"active" => true, "since" => a["since"] || Core.iso(grew), "alerted_at" => Core.iso(t)})
        event(st, "stalled", st.last, "no log growth for #{Core.fmt_dur((t - grew) / 1000)}", t)
      else
        st
      end
    else
      st
    end
  end

  defp check_idle(st, t) do
    iw = st.w["spec"]["idle_when"]

    if is_map(iw) and t >= (st.w["idle_next_at"] || 0) do
      st = put_in(st.w["idle_next_at"], t + round(iw["every"] * 1000))
      r = run_cmd(st, iw["cmd"], 30_000)

      v =
        case Float.parse(String.trim(r.stdout)) do
          {f, _} -> f
          _ -> nil
        end

      a = st.w["alerts"]["idle"]

      cond do
        v == nil ->
          st

        if(iw["below"], do: v < iw["threshold"], else: v > iw["threshold"]) ->
          since = Core.parse_iso(a["below_since"]) || t
          st = put_in(st.w["alerts"]["idle"]["below_since"], Core.iso(since))

          if t - since >= iw["for"] * 1000 and a["alerted_at"] == nil do
            st = put_in(st.w["alerts"]["idle"], %{"active" => true, "since" => Core.iso(since), "alerted_at" => Core.iso(t), "below_since" => Core.iso(since)})
            event(st, "idle", r, "metric #{v} #{if iw["below"], do: "<", else: ">"} #{iw["threshold"]} for #{Core.fmt_dur((t - since) / 1000)}", t)
          else
            st
          end

        true ->
          put_in(st.w["alerts"]["idle"], Core.fresh_alerts()["idle"])
      end
    else
      st
    end
  end

  defp check_limits(st, t) do
    w = st.w
    created = Core.parse_iso(w["created_at"]) || t
    limit = created + round(w["spec"]["max_runtime"] * 1000)

    cond do
      t >= limit ->
        end_watch(st, "expired", nil, "max_runtime #{Core.fmt_dur(w["spec"]["max_runtime"])} reached", t)

      t >= limit - 30 * 60_000 and w["alerts"]["near_limit"]["alerted_at"] == nil ->
        st = put_in(st.w["alerts"]["near_limit"]["alerted_at"], Core.iso(t))
        event(st, "near_limit", nil, "max_runtime ends in #{Core.fmt_dur((limit - t) / 1000)}", t)

      true ->
        st
    end
  end

  defp end_watch(st, state, r, trigger, t) do
    trigger = hub_call(st, {:end_guard, st.w, state, r, trigger}, trigger)
    w = finish(st.w, state, trigger, t)
    st = event(%{st | w: w}, state, r, trigger, t)
    GenServer.cast(st.hub, {:untrack, w["id"]})
    st
  end

  defp finish(w, state, reason, t), do: Map.merge(w, %{"state" => state, "ended_at" => Core.iso(t), "end_reason" => reason, "updated_at" => Core.iso(t)})

  defp event(st, kind, r, trigger, t) do
    w = st.w
    owner_name = st.cfg.owner_name.(w["owner"])
    d = Core.digest(w, kind, r, trigger, t, owner_name)
    w = Map.merge(w, %{"last_digest" => d, "last_event" => %{"kind" => kind, "at" => Core.iso(t)}})
    pg = w["progress"]
    st.cfg.emit.("watch.event", w["owner"], %{"watch" => w["id"], "kind" => kind, "digest" => d, "pct" => pg["pct"], "eta" => pg["eta"]}, "watch #{w["name"]}: #{kind} — #{trigger}")
    if kind in (w["spec"]["wake_on"] || []), do: GenServer.cast(st.hub, {:queue_wake, w, kind, d, self()})
    %{st | w: w}
  end
end
