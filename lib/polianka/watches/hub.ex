defmodule Polianka.Watches.Hub do
  @moduledoc """
  The topic-wide half of ext/src/watch/watches.ts WatchManager: the armed-watch index (names, the 50 cap), guard
  groups (D122 advisory trips, runaway hard stops, cooldowns, infra exclusions), the parallel-check budget and the
  per-owner wake batch. Each armed watch is its own `Polianka.Watches.Watch` process; it calls in here, this process
  never calls a watch synchronously.

  Config (`cfg`, a map built by `Polianka.Watches`): `emit(type, node, payload, takeaway)`,
  `wake(owner, text, details, :steer | :followUp) :: :delivered | :queued | :pending_resume`, `resolve_owner(owner) ::
  {owner, reason | nil}`, `owner_name(sid)`, `default_cwd(owner)`, `guard_config(group) :: map | nil`,
  `infra_now() :: String.t() | nil`, `hard_stop(group, text)`, `now() :: ms`, `run(cmd, cwd, timeout_ms, env)`.

  Every callback except `wake` and `run` runs inside this topic-wide process: it must not block (cast/send only).
  `wake` runs in a supervised task with a deadline; a failure is retried #{3} times with backoff, then the wakes are
  held (persisted on the watch rows as `held_wakes`) until `owner_resumed`.
  """
  use GenServer
  require Logger
  alias Polianka.Watches.{Core, Wake, Watch}

  @vsn 2

  @default_cooldown_min 15
  @max_cooldown_ms 2 * 3_600_000
  @hard_factor 3
  @runaway_window_ms 30 * 60_000
  @hard_expiry_ms 2 * 3_600_000
  @repeat_trips 3
  @infra_window_ms 120_000
  @tick_lag_ms 20_000
  @max_held 20
  @wake_tries 3
  # a watch whose check is this late past its due time (plus its own every + timeout) is stuck: kill and restart it
  @overdue_slack_ms 120_000
  # crashed or stuck watches restart from their last heartbeat at most this often per hour, then are removed
  @max_restarts 3

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @impl true
  def init(opts) do
    cfg = Keyword.fetch!(opts, :cfg)
    Process.send_after(self(), :tick, cfg.tick_ms)
    store = opts[:store]
    saved = (store && Agent.get(store, & &1)) || %{}

    # after a Hub crash the watches survive under the DynamicSupervisor: re-monitor them, keep guards and held wakes
    armed =
      for {id, a} <- Map.get(saved, :armed, %{}), Process.alive?(a.pid), into: %{} do
        Process.monitor(a.pid)
        {id, Map.merge(%{w: nil, due: nil}, a)}
      end

    st =
      Map.merge(defaults(), %{
        cfg: cfg,
        name: opts[:name] || self(),
        store: store,
        dsup: Keyword.fetch!(opts, :dsup),
        armed: armed,
        guards: Map.get(saved, :guards, %{}),
        pending: Map.get(saved, :pending, %{}),
        wakes: Map.get(saved, :wakes, %{}),
        tsup: opts[:tsup]
      })

    # wakes in flight when the previous Hub died: their task still reports to our name; if not, the deadline retries
    for {wid, _} <- st.wakes, do: Process.send_after(self(), {:wake_deadline, wid}, Map.get(cfg, :wake_timeout_ms, 30_000) + 5_000)
    # retries and buffered batches that were waiting on the old Hub's timers go out again now
    st =
      Enum.reduce(Map.get(saved, :retrying, %{}), st, fn {_, wk}, st -> send_wake(st, wk.owner, wk.items, wk.tries) end)

    st = Enum.reduce(Map.get(saved, :wake_buf, %{}), st, fn {owner, items}, st -> buffer(st, owner, items) end)
    {:ok, persist(st)}
  end

  defp defaults do
     %{
       cfg: nil,
       name: nil,
       store: nil,
       dsup: nil,
       armed: %{},
       guards: %{},
       pending: %{},
       wakes: %{},
       retrying: %{},
       tsup: nil,
       persisted: nil,
       wake_buf: %{},
       inflight: 0,
       slots: %{},
       hub_down: false,
       hub_up_at: 0,
       hub_was_live: false,
       last_tick: 0,
       lag_until: 0,
       lag_why: "",
       restarts: %{}
     }
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, Map.merge(defaults(), st)}

  @impl true
  def handle_call(msg, from, st) do
    case do_call(msg, from, st) do
      {:reply, r, st} -> {:reply, r, persist(st)}
    end
  end

  @impl true
  def handle_cast({:cmd_result, _, %{"id" => id, "ok" => ok}}, st), do: {:noreply, persist(cmd_done(st, id, ok))}
  def handle_cast(msg, st), do: (({:noreply, st} = do_cast(msg, st)); {:noreply, persist(st)})

  @impl true
  def handle_info(msg, st), do: (({:noreply, st} = do_info(msg, st)); {:noreply, persist(st)})

  # survives a Hub restart (the Store is started before the Hub under rest_for_one)
  defp persist(%{store: nil} = st), do: st

  defp persist(st) do
    buf = Map.new(st.wake_buf, fn {o, b} -> {o, b.items} end)
    snap = %{armed: st.armed, guards: st.guards, pending: st.pending, wakes: st.wakes, retrying: st.retrying, wake_buf: buf}
    if snap != st.persisted, do: Agent.update(st.store, fn _ -> snap end)
    %{st | persisted: snap}
  end

  defp now(st), do: st.cfg.now.()

  # ------------------------------------------------------------------ calls

  def do_call({:register, spec, caller}, _from, st) do
    st = expire_guards(st)

    try do
      s = Core.normalize(Map.put(Core.stringify(spec), "owner", caller.owner), min_every: st.cfg.min_every)
      if Enum.any?(st.armed, fn {_, a} -> a.name == s["name"] end), do: raise(ArgumentError, "name_taken: an armed watch named #{s["name"]} exists")
      if map_size(st.armed) >= 50, do: raise(ArgumentError, "too_many_watches")
      {g, st} = guard(st, s["guard"])
      if g["state"] == "tripped" and g["kind"] == "hard", do: raise(ArgumentError, hard_text(st, s["guard"], g))
      s = Map.put_new_lazy(s, "cwd", fn -> st.cfg.default_cwd.(caller.owner) end)
      w = Core.new_watch(s, caller, now(st), sandboxed: st.cfg.sandboxed)
      emit(st, "watch.registered", w["owner"], w, nil)
      {:ok, pid} = start_watch(st, w, first_check: true)
      advisory = if g["state"] == "tripped", do: advisory_text(st, s["guard"], g)
      {:reply, {:ok, pid, w, advisory}, track(st, w, pid)}
    rescue
      e in ArgumentError -> {:reply, {:error, e.message}, st}
    end
  end

  def do_call({:restore, rows, guard_rows}, from, st), do: do_call({:restore, rows, guard_rows, []}, from, st)

  def do_call({:restore, rows, guard_rows, wake_rows}, _from, st) do
    st =
      Enum.reduce(guard_rows, st, fn r, st ->
        why = decode(r["why"]) || %{}
        {g, st} = guard(st, r["grp"])

        g =
          Map.merge(g, %{
            "state" => if(r["state"] == "tripped", do: "tripped", else: "ok"),
            "failures_in_a_row" => r["failures"] || 0,
            "threshold" => r["threshold"] || g["threshold"],
            "tripped_at" => r["tripped_at"],
            "kind" => why["kind"] || "advisory",
            "cooldown_until" => why["cooldown_until"],
            "trips" => why["trips"] || g["trips"],
            "fail_log" => why["fail_log"] || g["fail_log"],
            "advised" => why["advised"] || g["advised"],
            "why" => if(r["state"] == "tripped", do: Map.drop(why, ["trips", "fail_log", "advised"]))
          })

        put_in(st.guards[r["grp"]], g)
      end)

    t = now(st)

    st =
      Enum.reduce(rows, st, fn row, st ->
        case Core.held_rows(row) do
          [_ | _] = hw ->
            w = Core.from_row(row, t)
            items = Enum.map(hw, &%{id: w["id"], kind: &1["kind"], text: &1["digest"], w: w, at: &1["at"]})
            update_in(st.pending[w["owner"]], &((&1 || []) ++ items) |> Enum.uniq_by(fn i -> key(i) end) |> Enum.take(-@max_held))

          _ ->
            st
        end
      end)

    st = restore_outbox(st, rows, wake_rows, t)

    {counts, st} = carryover(st, rows, t)
    st = Map.put(st, :carryover, counts)
    {:reply, {:ok, counts.started}, st}
  end

  def do_call(:carryover, _from, st), do: {:reply, Map.get(st, :carryover), st}

  def do_call({:lookup, id_or_name}, _from, st) do
    hit =
      Enum.find(st.armed, fn {id, _} -> id == id_or_name end) ||
        Enum.find(st.armed, fn {_, a} -> a.name == id_or_name end)

    {:reply, (hit && elem(hit, 1).pid) || nil, st}
  end

  def do_call(:armed, _from, st), do: {:reply, Enum.map(st.armed, fn {id, a} -> {id, a.pid} end), st}

  # slots are held per watch pid (monitored), so a watch that dies mid-check gives its slot back (bug review MED)
  def do_call(:acquire, {pid, _}, st) do
    slots = Map.get(st, :slots, %{})

    cond do
      # a grant whose reply the watch missed (call timeout): it still holds this one
      Map.has_key?(slots, pid) -> {:reply, true, st}
      map_size(slots) >= st.cfg.max_parallel -> {:reply, false, st}
      true ->
        ref = Process.monitor(pid)
        slots = Map.put(slots, pid, ref)
        {:reply, true, Map.merge(st, %{slots: slots, inflight: map_size(slots)})}
    end
  end

  # a watch ended (done/failed/expired): guard accounting, returns the trigger text to use
  def do_call({:end_guard, w, state, r, trigger}, _from, st) do
    gname = w["spec"]["guard"]
    {_, st} = guard(st, gname)

    {trigger, st} =
      case state do
        "failed" ->
          case infra_reason(st, w, r) || setup_reason(w, r) do
            nil ->
              {trigger, count_failure(st, w)}

            infra ->
              st = update_in(st.guards[gname]["infra_skipped"], &((&1 || 0) + 1))
              {"#{trigger} (infra: #{infra}; not counted toward guard '#{gname}')", st}
          end

        "done" ->
          st = update_in(st.guards[gname], &Map.merge(&1, %{"failures_in_a_row" => 0, "fail_log" => []}))
          g = st.guards[gname]

          st =
            if g["state"] == "tripped" and g["kind"] != "hard",
              do: do_reset(st, gname, %{"kind" => "auto", "via" => "success", "reason" => "watch #{w["name"]} finished OK"}),
              else: st

          {trigger, st}

        _ ->
          {trigger, st}
      end

    {:reply, trigger, st}
  end

  def do_call({:reset_guard, group, by}, _from, st) do
    st = do_reset(st, group, by)
    {:reply, st.guards[group], st}
  end

  def do_call(:guards, _from, st), do: {:reply, expire_guards(st).guards, expire_guards(st)}

  def do_call({:tripped_for, cmd}, _from, st) do
    st = expire_guards(st)
    {:reply, tripped_for(st, cmd), st}
  end

  def do_call({:submit_verdict, cmd, node}, _from, st) do
    st = expire_guards(st)

    case tripped_for(st, cmd) do
      nil ->
        {:reply, %{block: false}, st}

      %{"group" => grp} ->
        g = st.guards[grp]

        cond do
          g["kind"] == "hard" ->
            {:reply, %{block: true, hard: true, reason: hard_text(st, grp, g), group: grp, why: g["why"]}, st}

          node in (g["advised"] || []) ->
            {:reply, %{block: false}, st}

          true ->
            st = update_in(st.guards[grp]["advised"], &((&1 || []) ++ [node]))

            {:reply,
             %{
               block: true,
               hard: false,
               group: grp,
               why: g["why"],
               reason: "#{advisory_text(st, grp, g)}\nNext: re-run the same command to go ahead anyway, or record a fact/dead_end with your diagnosis first."
             }, st}
        end
    end
  end

  def do_call({:on_diagnosis, node, type, manager?}, _from, st) when type in ["fact", "dead_end"] do
    st =
      Enum.reduce(st.guards, st, fn {grp, g}, st ->
        mine = Enum.any?(g["fail_log"] || [], &(&1["owner"] == node))
        ok = if g["kind"] == "hard", do: manager?, else: manager? or mine
        if g["state"] == "tripped" and ok, do: do_reset(st, grp, %{"kind" => "diagnosis", "via" => "ledger", "reason" => "#{type} recorded"}), else: st
      end)

    {:reply, :ok, st}
  end

  def do_call({:on_diagnosis, _, _, _}, _from, st), do: {:reply, :ok, st}

  def do_call({:hub_up, up}, _from, st) do
    t = now(st)
    st = if up and st.hub_down and st.hub_was_live, do: %{st | hub_up_at: t}, else: st
    st = if up, do: %{st | hub_was_live: true}, else: st
    {:reply, :ok, %{st | hub_down: not up and st.hub_was_live}}
  end

  def do_call({:untrack, id}, _from, st), do: {:reply, :ok, %{st | armed: Map.delete(st.armed, id)}}

  def do_cast({:queue_wake, w, kind, digest, pid}, st), do: do_cast({:queue_wake, w, kind, digest, pid, nil}, st)

  def do_cast({:queue_wake, w, kind, digest, pid, wid}, st) do
    {res_owner, reason} =
      try do
        st.cfg.resolve_owner.(w["owner"])
      catch
        _, _ -> {w["owner"], nil}
      end

    {w, note} =
      if res_owner != w["owner"] do
        h = %{"owner" => w["owner"], "at" => Core.iso(now(st)), "reason" => reason || "stopped"}
        note = "(re-owned: original owner #{st.cfg.owner_name.(w["owner"])} #{reason || "stopped"})"
        w = w |> Map.update!("owner_history", &(&1 ++ [h])) |> Map.put("owner", res_owner) |> put_in(["spec", "owner"], res_owner)
        emit(st, "watch.registered", w["owner"], w, nil)
        if pid, do: send(pid, {:reowned, w})
        {w, note}
      else
        {w, nil}
      end

    text = Core.wake_text(w, kind, digest, note, st.guards[w["spec"]["guard"]], now(st), st.cfg.owner_name.(w["owner"]))
    st = if st.armed[w["id"]], do: put_in(st.armed[w["id"]].owner, w["owner"]), else: st
    {:noreply, buffer(st, w["owner"], [%{id: w["id"], kind: kind, text: text, w: w, at: Core.iso(now(st)), wid: wid}])}
  end

  def do_cast({:beat, pid, w}, st) do
    case st.armed[w["id"]] do
      %{pid: ^pid} = a -> {:noreply, put_in(st.armed[w["id"]], %{a | w: w, due: due(w), owner: w["owner"] || a.owner})}
      _ -> {:noreply, st}
    end
  end

  def do_cast({:untrack, id}, st), do: {:noreply, %{st | armed: Map.delete(st.armed, id)}}

  def do_cast({:release, pid}, st), do: {:noreply, free_slot(st, pid)}
  # pre-slot callers (hot upgrade): nothing to match, keep the count consistent
  def do_cast(:release, st), do: {:noreply, st}

  # the owner session resumed: deliver the wakes held for it
  def do_cast({:owner_ended, owner, why}, st) do
    for {_id, %{owner: ^owner, pid: pid}} <- st.armed, do: GenServer.cast(pid, {:owner_ended, why})
    {:noreply, st}
  end

  def do_cast({:owner_resumed, owner}, st) do
    {held, pending} = Map.pop(st.pending, owner, [])
    st = %{st | pending: pending}

    for i <- held |> Enum.reject(&outbox?/1) |> Enum.uniq_by(& &1.id) do
      if a = st.armed[i.id], do: send(a.pid, {:held_wakes, []}), else: emit(st, "watch.registered", owner, Map.put(i.w, "held_wakes", []), nil)
    end

    {:noreply, if(held == [], do: st, else: buffer(st, owner, held))}
  end

  def do_info(:tick, st) do
    t = now(st)

    st =
      if st.last_tick > 0 and t - st.last_tick > @tick_lag_ms,
        do: %{st | lag_until: t + @infra_window_ms, lag_why: "the root was blocked for #{round((t - st.last_tick) / 1000)} s"},
        else: st

    Process.send_after(self(), :tick, st.cfg.tick_ms)
    {:noreply, %{st | last_tick: t} |> expire_guards() |> sweep_overdue(t) |> checkpoint(t)}
  end

  def do_info(:sweep, st), do: {:noreply, sweep_overdue(st, now(st))}
  def do_info(:checkpoint, st), do: {:noreply, checkpoint(st, now(st))}

  def do_info({:flush, owner}, st) do
    {buf, rest} = Map.pop(st.wake_buf, owner)
    st = %{st | wake_buf: rest}
    {:noreply, if(buf && buf.items != [], do: send_wake(st, owner, buf.items, 0), else: st)}
  end

  # the wake task reports to the Hub's registered name, so a restarted Hub still gets it (the batch is persisted)
  def do_info({:wake_done, wid, res}, st) do
    case Map.pop(st.wakes, wid) do
      {nil, _} ->
        {:noreply, st}

      {wk, wakes} ->
        st = %{st | wakes: wakes}

        cond do
          res in [:delivered, :queued, :ok] ->
            {:noreply, mark(st, wk.owner, wk.items, "delivered")}

          res != :pending_resume and wk.tries + 1 < @wake_tries ->
            Logger.warning("watch wake to #{wk.owner} failed (#{Core.truncate(inspect(res), 200)}); retrying")
            Process.send_after(self(), {:wake_retry, wk.owner, wk.items, wk.tries + 1}, st.cfg.batch_ms * Integer.pow(4, wk.tries + 1))
            {:noreply, %{st | retrying: Map.put(st.retrying, wid, wk)}}

          true ->
            {:noreply, hold(st, wk.owner, wk.items)}
        end
    end
  end

  def do_info({:wake_retry, owner, items, tries}, st) do
    keys = MapSet.new(items, &key/1)
    st = %{st | retrying: st.retrying |> Enum.reject(fn {_, wk} -> wk.owner == owner and MapSet.new(wk.items, &key/1) == keys end) |> Map.new()}
    {:noreply, send_wake(st, owner, items, tries)}
  end

  # a wake that never reported back (task supervisor gone, or lost across a restart): treat it as failed
  def do_info({:wake_deadline, wid}, st) do
    if Map.has_key?(st.wakes, wid), do: do_info({:wake_done, wid, {:error, :no_report}}, st), else: {:noreply, st}
  end

  def do_info({:DOWN, _, :process, pid, reason}, st) do
    st = free_slot(st, pid)
    {gone, armed} = Enum.split_with(st.armed, fn {_, a} -> a.pid == pid end)
    st = %{st | armed: Map.new(armed)}

    st =
      case {gone, reason} do
        {[{id, a}], r} when r not in [:normal, :shutdown] and not (is_tuple(r) and elem(r, 0) == :shutdown) ->
          why = if Map.get(a, :killing), do: "it stopped checking (no heartbeat)", else: "watch process crashed: #{Core.truncate(inspect(r), 200)}"

          case restart(st, id, a, why) do
            {:ok, st} -> st
            {:error, st} -> removed(st, id, a, why)
          end

        _ ->
          st
      end

    {:noreply, st}
  end

  def do_info(_, st), do: {:noreply, st}

  # every checkpoint_ms (default 10 min), each armed watch that checked since its last checkpoint records its live
  # state, so a node restart resumes its counters, progress samples and clocks instead of starting over
  defp checkpoint(st, t) do
    every = Map.get(st.cfg, :checkpoint_ms, 600_000)

    Enum.reduce(st.armed, st, fn {id, a}, st ->
      w = a[:w]
      last = is_map(w) && get_in(w, ["checks", "last_at"])

      if is_map(w) and w["state"] == "armed" and last != a[:ckpt_last] and t - (a[:ckpt_at] || 0) >= every do
        emit(st, "watch.event", a.owner, %{"watch" => id, "kind" => "checkpoint", "state" => Core.checkpoint(w, t)}, nil)
        update_in(st.armed[id], &Map.merge(&1, %{ckpt_at: t, ckpt_last: last}))
      else
        st
      end
    end)
  end


  defp removed(st, id, a, why) do
    emit(st, "watch.removed", a.owner, %{"watch" => id, "reason" => why, "by" => "system"}, "watch #{a.name} removed")
    w = %{"id" => id, "name" => a.name, "owner" => a.owner, "spec" => %{}, "held_wakes" => []}
    buffer(st, a.owner, [%{id: id, kind: "error", w: w, text: "Watch #{a.name} (#{id}) stopped unexpectedly (#{why}). Re-register it with hub_watch if it is still needed."}])
  end

  # ------------------------------------------------------------------ helpers

  # outbox rows not yet delivered go out again: an away owner gets them held until it resumes
  defp restore_outbox(st, rows, wake_rows, t) do
    by_id = Map.new(rows, &{&1["id"], &1})
    known = MapSet.new(Enum.flat_map(Map.values(st.pending), & &1) ++ Enum.flat_map(Map.values(st.wake_buf), & &1.items), &key/1)

    wake_rows
    |> Enum.filter(&(&1["state"] in ["queued", "held"] and is_binary(&1["id"]) and not MapSet.member?(known, &1["id"])))
    |> Enum.sort_by(&(&1["at"] || ""))
    |> Enum.group_by(& &1["owner"])
    |> Enum.reduce(st, fn {owner, ws}, st ->
      items =
        for r <- ws do
          w = Core.from_row(by_id[r["watch"]] || %{"id" => r["watch"], "name" => r["watch"], "owner" => owner, "state" => "done"}, t)
          w = Map.put(w, "owner", owner)

          text =
            try do
              Core.wake_text(w, r["kind"], r["digest"] || "", nil, st.guards[w["spec"]["guard"]], t, st.cfg.owner_name.(owner))
            rescue
              _ -> "[polianka watch] #{w["name"]} — #{String.upcase(to_string(r["kind"]))} (#{w["id"]})\nDigest:\n#{r["digest"]}"
            end

          %{id: w["id"], kind: r["kind"], text: text, w: w, at: r["at"], wid: r["id"]}
        end

      buffer(st, owner, items)
    end)
  end

  defp free_slot(st, pid) do
    case Map.pop(Map.get(st, :slots, %{}), pid) do
      {nil, _} -> st
      {ref, slots} -> (Process.demonitor(ref, [:flush]); Map.merge(st, %{slots: slots, inflight: map_size(slots)}))
    end
  end

  defp start_watch(st, w, extra) do
    DynamicSupervisor.start_child(st.dsup, {Watch, [w: w, hub: st.name, cfg: st.cfg] ++ extra})
  end

  # Every armed projection row becomes a running v3 watch or is closed visibly: a pre-v3 (TS-era) row is
  # re-registered in v3 shape (same id, owner, name; its spec normalized), a row that cannot run (bad spec,
  # past max_runtime, duplicate name, start failure) gets watch.removed plus a CLOSED wake to its owner.
  # Nothing is left armed in the projection without a process, so Jobs and hub_watches agree.
  defp carryover(st, rows, t) do
    zero = %{started: 0, converted: 0, closed: 0, failed: 0, ids: %{converted: [], closed: [], failed: []}}

    rows
    |> Enum.filter(&((&1["state"] || "armed") == "armed" and not Map.has_key?(st.armed, &1["id"])))
    |> Enum.sort_by(&{&1["created_at"] || "", &1["id"]})
    |> Enum.reduce({zero, st}, fn row, {c, st} ->
      taken = MapSet.new(st.armed, fn {_, a} -> a.name end)

      case Core.carryover(row, t, min_every: st.cfg.min_every, taken: taken) do
        {:ok, w, converted?} ->
          if converted?, do: emit(st, "watch.registered", w["owner"], w, "watch #{w["name"]} carried over to v3")

          case start_watch(st, w, []) do
            {:ok, pid} ->
              c = %{c | started: c.started + 1}
              c = if converted?, do: bump(c, :converted, w["id"]), else: c
              {c, track(st, w, pid)}

            e ->
              Logger.warning("watch carryover: #{w["id"]} did not start: #{inspect(e, limit: 5)}")
              {bump(c, :failed, w["id"]), close(st, w, "could not be restarted after the hub restart (#{inspect(e, limit: 3)})")}
          end

        {:close, w, why} ->
          {bump(c, :closed, w["id"]), close(st, w, why)}
      end
    end)
  end

  defp bump(c, k, id), do: c |> Map.update!(k, &(&1 + 1)) |> update_in([:ids, k], &[id | &1])

  defp close(st, w, why) do
    reason = "closed at hub restart: " <> why
    emit(st, "watch.removed", w["owner"], %{"watch" => w["id"], "reason" => reason, "by" => "system"}, "watch #{w["name"]} closed")
    {:noreply, st} = do_cast({:queue_wake, w, "closed", reason <> ". Re-register it with hub_watch if you still need it.", nil}, st)
    st
  end

  defp emit(st, type, node, payload, takeaway) do
    st.cfg.emit.(type, node, payload, takeaway)
  catch
    k, e -> Logger.warning("watch emit #{type} failed: #{inspect({k, e})}")
  end

  defp key(%{wid: k}) when is_binary(k), do: k
  defp key(i), do: {i.id, i.kind, i[:at]}

  defp outbox?(i), do: is_binary(i[:wid])

  # outbox rows (created by the watch.event that carried the wake) move to delivered or held
  defp mark(st, owner, items, state) do
    case for(i <- items, outbox?(i), do: i.wid) |> Enum.uniq() do
      [] -> st
      wids -> (emit(st, "watch.event", owner, %{"watch" => hd(items).id, "kind" => "wake", "wakes" => wids, "state" => state}, "watch wakes #{state} (#{length(wids)})"); st)
    end
  end

  defp send_wake(st, owner, items, tries) do
    {items, text, details, steer} = Wake.compose(items, &Core.wake_order/1)
    f = if Map.get(st.cfg, :topic) && Polianka.Flags.on?(st.cfg.topic, :command_log), do: &via_log/4, else: &send_task(&1, &2, &3, tries, &4)
    f.(st, owner, items, {text, details, steer})
  end

  # flag :command_log on: the batch is one command in the topic's queue; its result comes back as {:cmd_result, ...}
  defp via_log(st, owner, items, parts) do
    {cmd, item} = Wake.build(st.cfg, owner, items, parts, self())

    case Polianka.Commands.Queue.submit(st.cfg.topic, item) do
      :ok -> %{st | wakes: Map.put(st.wakes, cmd["id"], %{owner: owner, items: items, tries: 0, cmd: true})}
      _ -> send_task(st, owner, items, 0, parts)
    end
  end

  # flag :command_log: the queue's final answer for a wake command (delivered, or dead/expired and held for resume)
  defp cmd_done(st, id, ok) do
    {wk, wakes} = Map.pop(st.wakes, id)
    st = %{st | wakes: wakes}
    if wk, do: (if ok, do: mark(st, wk.owner, wk.items, "delivered"), else: hold(st, wk.owner, wk.items)), else: st
  end

  defp no_sup(st, wid), do: elem(do_info({:wake_done, wid, {:error, :no_task_supervisor}}, st), 1)

  defp send_task(st, owner, items, tries, {text, details, steer}) do
    wake = st.cfg.wake
    tmo = Map.get(st.cfg, :wake_timeout_ms, 30_000)
    wid = System.unique_integer([:positive])
    run = Wake.runner(%{wake: wake, owner: owner, text: text, details: details, steer: steer, tmo: tmo, hub: st.name, wid: wid})

    started =
      case st.tsup && Task.Supervisor.start_child(st.tsup, run) do
        {:ok, _} -> true
        nil -> (spawn(run); true)
        _ -> false
      end

    st = %{st | wakes: Map.put(st.wakes, wid, %{owner: owner, items: items, tries: tries})}

    if started, do: (Process.send_after(self(), {:wake_deadline, wid}, tmo + 5_000); st), else: no_sup(st, wid)
  end

  # keep wakes for an owner that is away (or after retries ran out) until owner_resumed; deduped, bounded
  defp hold(st, owner, items) do
    Logger.info("watch wakes for #{owner} held until it resumes")
    held = Enum.uniq_by((st.pending[owner] || []) ++ items, &key/1) |> Enum.take(-@max_held)
    st = put_in(st.pending[owner], held)
    {out, legacy} = Enum.split_with(items, &outbox?/1)
    st = mark(st, owner, out, "held")

    # wakes queued before the outbox existed keep their copy on the watch row
    for id <- legacy |> Enum.map(& &1.id) |> Enum.uniq() do
      mine = Enum.filter(held, &(&1.id == id and not outbox?(&1)))
      list = Enum.map(mine, &%{"kind" => &1.kind, "at" => &1[:at], "digest" => Core.truncate(&1.text, 400)})

      case st.armed[id] do
        %{pid: pid} -> send(pid, {:held_wakes, list})
        _ -> emit(st, "watch.registered", owner, Map.put(List.last(mine).w, "held_wakes", list), nil)
      end
    end

    st
  end

  # per-owner wake batch: capped, and flushed at most batch_ms * @max_batch_age after its first item
  defp buffer(st, owner, new) do
    t = now(st)
    b = Map.get(st.wake_buf, owner, %{items: [], tref: nil, first: t})
    items = Wake.merge(b.items, new, &key/1)
    old? = Wake.old?(b.first, t, st.cfg.batch_ms)

    tref =
      cond do
        b.tref && old? -> b.tref
        true ->
          if b.tref, do: Process.cancel_timer(b.tref)
          Process.send_after(self(), {:flush, owner}, Wake.flush_delay(items, st.cfg.batch_ms))
      end

    put_in(st.wake_buf[owner], %{b | items: items, tref: tref})
  end

  defp track(st, w, pid) do
    Process.monitor(pid)
    put_in(st.armed[w["id"]], %{name: w["name"], owner: w["owner"], pid: pid, w: w, due: nil})
  end

  # when the next heartbeat is overdue: the next check time plus the check's own interval and timeout, plus slack
  # for a full parallel budget
  defp due(w) do
    s = w["spec"] || %{}
    if is_integer(w["checks"]["next_at"]),
      do: w["checks"]["next_at"] + round(((s["every"] || 60) + (s["timeout"] || 120)) * 1000) + @overdue_slack_ms
  end

  # a live watch that stopped checking (a hung check, a lost timer) is killed; the DOWN handler restarts it
  defp sweep_overdue(st, t) do
    Enum.reduce(st.armed, st, fn {id, a}, st ->
      if is_integer(a[:due]) and t > a.due and not Map.get(a, :killing, false) do
        Logger.warning("watch #{a.name} (#{id}) missed its check by #{round((t - a.due) / 1000)} s: restarting it")
        Process.exit(a.pid, :kill)
        put_in(st.armed[id][:killing], true)
      else
        st
      end
    end)
  end

  # restart a crashed or stuck watch from its last heartbeat state, at most @max_restarts times per hour
  defp restart(st, id, a, why) do
    t = now(st)
    recent = Enum.filter(Map.get(st.restarts, id, []), &(t - &1 < 3_600_000))
    w = a[:w]

    if is_map(w) and w["state"] == "armed" and length(recent) < @max_restarts do
      w = put_in(w, ["checks", "next_at"], t + :rand.uniform(5000) - 1)

      case start_watch(st, w, []) do
        {:ok, pid} ->
          Logger.warning("watch #{a.name} (#{id}) restarted after #{why}")
          emit(st, "watch.event", a.owner, %{"watch" => id, "kind" => "restarted", "digest" => Core.truncate("restarted after #{why}", 200)}, nil)
          {:ok, track(%{st | restarts: Map.put(st.restarts, id, recent ++ [t])}, w, pid)}

        _ ->
          {:error, st}
      end
    else
      {:error, st}
    end
  end

  defp decode(nil), do: nil
  defp decode(m) when is_map(m), do: m

  defp decode(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  defp guard(st, group) do
    case st.guards[group] do
      nil ->
        cfg = st.cfg.guard_config.(group) || %{}

        g =
          %{
            "failures_in_a_row" => 0,
            "threshold" => cfg["failures_in_a_row"] || 3,
            "state" => "ok",
            "tripped_at" => nil,
            "recent" => [],
            "submit_regex" => cfg["submit_regex"],
            "submit_re" => compile_re(cfg["submit_regex"]),
            "reset" => nil,
            "why" => nil,
            "kind" => "advisory",
            "cooldown_until" => nil,
            "trips" => [],
            "fail_log" => [],
            "infra_skipped" => 0,
            "advised" => []
          }
          |> then(&if(cfg["cooldown_min"], do: Map.put(&1, "cooldown_min", cfg["cooldown_min"]), else: &1))

        {g, put_in(st.guards[group], g)}

      g ->
        {g, st}
    end
  end

  defp cooldown_ms(g, trips), do: min((g["cooldown_min"] || @default_cooldown_min) * 60_000 * Integer.pow(2, max(0, trips - 1)), @max_cooldown_ms)

  defp expire_guards(st) do
    t = now(st)

    Enum.reduce(st.guards, st, fn {grp, g}, st ->
      until =
        if g["state"] == "tripped",
          do: Core.parse_iso(g["cooldown_until"]) || ((tr = Core.parse_iso(g["tripped_at"])) && tr + cooldown_ms(g, 1))

      if until && t >= until, do: do_reset(st, grp, %{"kind" => "auto", "via" => "cooldown", "reason" => "cooldown over"}), else: st
    end)
  end

  defp do_reset(st, group, by) do
    {g, st} = guard(st, group)
    by = Core.stringify(by || %{})
    kind = by["kind"] || "human"
    was = g["state"]
    reason = by["reason"] && String.slice(to_string(by["reason"]), 0, 300)

    g =
      Map.merge(g, %{
        "state" => "ok",
        "kind" => "advisory",
        "failures_in_a_row" => 0,
        "recent" => [],
        "fail_log" => [],
        "advised" => [],
        "cooldown_until" => nil,
        "reset" => %{"by" => kind, "via" => by["via"] || "tui", "at" => Core.iso(now(st))} |> then(&if(reason, do: Map.put(&1, "reason", reason), else: &1)),
        "why" => nil
      })

    who =
      case kind do
        "human" -> "reset by Lili"
        "manager" -> "reset by the manager"
        _ -> "cleared (#{by["reason"] || kind})"
      end

    if was == "tripped" or kind in ["human", "manager"] do
      p = %{"group" => group, "state" => "reset", "failures" => 0, "threshold" => g["threshold"], "by" => kind}
      p = if reason, do: Map.put(p, "reason", reason), else: p
      emit(st, "watch.guard", "", p, "watch guard '#{group}' #{who}")
    end

    put_in(st.guards[group], g)
  end

  defp compile_re(s) when is_binary(s) do
    case Regex.compile(s) do
      {:ok, re} -> re
      _ -> nil
    end
  end

  defp compile_re(_), do: nil

  defp tripped_for(st, cmd) do
    Enum.find_value(st.guards, fn {grp, g} ->
      re = Map.get_lazy(g, "submit_re", fn -> compile_re(g["submit_regex"]) end)

      if g["state"] == "tripped" and re != nil and Regex.match?(re, cmd),
        do: Map.put(g, "group", grp)
    end)
  end

  defp left_min(st, g) do
    case Core.parse_iso(g["cooldown_until"]) do
      nil -> 0
      u -> max(1, ceil((u - now(st)) / 60_000))
    end
  end

  def advisory_text(st, group, g) do
    left = left_min(st, g)

    "Advisory (not a block): watch guard '#{group}' tripped after #{g["failures_in_a_row"]} watched jobs failed in a row (#{Enum.join(Enum.take(g["recent"], -4), " ")}). Diagnose before resubmitting: read the failure digests, check that fail_when matched what you think, and record a fact or dead_end. It clears itself when a watched job finishes OK#{if left > 0, do: ", in about #{left} min", else: ""}, or when you or the manager record the diagnosis."
  end

  def hard_text(st, group, g) do
    left = left_min(st, g)

    "Blocked: watch guard '#{group}' hard-stopped a runaway (#{(g["why"] || %{})["summary"] || "the same job failed again and again"}). Do not resubmit. Diagnose the failures, then the manager clears it (hub_watches reset_guard with the diagnosis, or a fact/dead_end from the manager)#{if left > 0, do: "; it lifts by itself in about #{left} min", else: ""}. Lili does not need to be asked.\nNext: contact_parent with your diagnosis."
  end

  # guards count job failures, not a broken check command (exit 126/127): that
  # is a setup mistake in the watch, not a failed run. First-check failures still
  # count, since a crash-on-submit loop fails on the first check.
  def setup_reason(_w, r) do
    if is_map(r) and r[:exit] in [126, 127], do: "check command not runnable (exit #{r[:exit]})"
  end

  defp infra_reason(st, w, r) do
    t = now(st)

    cond do
      st.hub_down ->
        "the hub link is down"

      st.hub_up_at > 0 and t - st.hub_up_at < @infra_window_ms ->
        "the hub link just reconnected"

      t < st.lag_until ->
        st.lag_why

      ext = st.cfg.infra_now.() ->
        ext

      r ->
        re =
          with %{"infra_regex" => s} when is_binary(s) <- st.cfg.guard_config.(w["spec"]["guard"]) || %{},
               {:ok, re} <- Regex.compile(s, "i") do
            re
          else
            _ -> Core.default_infra_re()
          end

        case Regex.run(re, "#{r.stdout}\n#{r.stderr}") do
          [m | _] -> ~s[node/network trouble in the check output ("#{Core.truncate(m, 60)}")]
          _ -> nil
        end

      true ->
        nil
    end
  end

  defp sig(w), do: w["spec"]["check"] |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 240)

  defp count_failure(st, w) do
    group = w["spec"]["guard"]
    {g, st} = guard(st, group)
    t = now(st)
    s = sig(w)

    g =
      g
      |> Map.update!("failures_in_a_row", &(&1 + 1))
      |> Map.update!("recent", &Enum.take(&1 ++ [w["id"]], -10))
      |> Map.update("fail_log", [], &Enum.take((&1 || []) ++ [%{"at" => Core.iso(t), "watch" => w["id"], "name" => w["name"], "owner" => w["owner"], "sig" => s}], -30))

    same = Enum.count(g["fail_log"], &(&1["sig"] == s and (Core.parse_iso(&1["at"]) || 0) >= t - @runaway_window_ms))

    cond do
      same >= @hard_factor * g["threshold"] and g["kind"] != "hard" ->
        why = %{
          "summary" => "#{same} failures of the same job (#{Core.truncate(w["name"], 40)}) in #{round(@runaway_window_ms / 60_000)} min",
          "by" => "rule",
          "rule" => "watch_guard:#{group}:runaway",
          "evidence" => g["fail_log"] |> Enum.take(-same) |> Enum.map(&%{"ref" => &1["watch"]}),
          "trips" => g["trips"] || [],
          "fail_log" => g["fail_log"]
        }

        g = Map.merge(g, %{"state" => "tripped", "kind" => "hard", "tripped_at" => g["tripped_at"] || Core.iso(t), "cooldown_until" => Core.iso(t + @hard_expiry_ms), "why" => why})
        text = "watch guard '#{group}' hard-stopped: #{why["summary"]}"

        emit(st, 
          "watch.guard",
          w["owner"],
          %{"group" => group, "state" => "tripped", "kind" => "hard", "failures" => g["failures_in_a_row"], "threshold" => g["threshold"], "why" => why, "cooldown_until" => g["cooldown_until"], "repeat" => true},
          text
        )

        st.cfg.hard_stop.(
          group,
          "[polianka watch guard] #{text}. New hub_watch and compute submits in this group are blocked for sessions until you clear it: diagnose with the owner, then hub_watches {reset_guard: \"#{group}\", note: \"<diagnosis>\"}. Lili does not need to be asked."
        )

        put_in(st.guards[group], g)

      g["state"] != "tripped" and g["failures_in_a_row"] >= g["threshold"] ->
        trips = Enum.filter(g["trips"] || [], &(t - (Core.parse_iso(&1) || 0) < 86_400_000)) ++ [Core.iso(t)]
        cd = cooldown_ms(g, length(trips))

        why = %{
          "summary" => "#{g["failures_in_a_row"]} watched jobs failed in a row",
          "by" => "rule",
          "rule" => "watch_guard:#{group}",
          "evidence" => g["recent"] |> Enum.take(-g["failures_in_a_row"]) |> Enum.map(&%{"ref" => &1}),
          "trips" => trips,
          "fail_log" => g["fail_log"]
        }

        g = Map.merge(g, %{"trips" => trips, "state" => "tripped", "kind" => "advisory", "tripped_at" => Core.iso(t), "advised" => [], "cooldown_until" => Core.iso(t + cd), "why" => why})

        emit(st, 
          "watch.guard",
          w["owner"],
          %{
            "group" => group,
            "state" => "tripped",
            "kind" => "advisory",
            "failures" => g["failures_in_a_row"],
            "threshold" => g["threshold"],
            "why" => why,
            "cooldown_until" => g["cooldown_until"],
            "repeat" => length(trips) >= @repeat_trips,
            "trips" => length(trips)
          },
          "watch guard '#{group}' paused (advisory): #{g["failures_in_a_row"]} watched jobs failed in a row; clears on the next success or in #{round(cd / 60_000)} min"
        )

        put_in(st.guards[group], g)

      true ->
        put_in(st.guards[group], g)
    end
  end
end
