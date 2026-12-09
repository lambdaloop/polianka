defmodule Polianka.Watches.Hub.Armed do
  @moduledoc false
  # The armed-watch index of the watches hub: registering, restoring and tracking watches, the parallel-check slots,
  # restarts of crashed or stuck watches and their checkpoints. Every function takes the hub state map and returns it
  # (plus a reply where the hub call needs one).
  require Logger
  alias Polianka.Watches.{Core, Restore, Watch}
  alias Polianka.Watches.Hub.{Guards, OwnerSweep, Wakes}
  import Polianka.Watches.Hub.Util, only: [emit: 5, now: 1]

  @tick_lag_ms 20_000
  @infra_window_ms 120_000
  # a watch whose check is this late past its due time (plus its own every + timeout) is stuck: kill and restart it
  @overdue_slack_ms 120_000
  # crashed or stuck watches restart from their last heartbeat at most this often per hour, then are removed
  @max_restarts 3

  @doc false
  def register(st, spec, caller) do
    st = Guards.expire_guards(st)

    try do
      s = Core.normalize(Map.put(Core.stringify(spec), "owner", caller.owner), min_every: st.cfg.min_every)

      can_wait!(st, s)

      if Enum.any?(st.armed, fn {_, a} -> a.name == s["name"] end),
        do: raise(ArgumentError, "name_taken: an armed watch named #{s["name"]} exists")

      if map_size(st.armed) >= 50, do: raise(ArgumentError, "too_many_watches")
      {g, st} = Guards.guard(st, s["guard"])
      if g["state"] == "tripped" and g["kind"] == "hard", do: raise(ArgumentError, Guards.hard_text(st, s["guard"], g))
      s = Map.put_new_lazy(s, "cwd", fn -> st.cfg.default_cwd.(caller.owner) end)
      w = Core.new_watch(s, caller, now(st), watch_opts(st, caller))
      emit(st, "watch.registered", w["owner"], w, nil)
      {:ok, pid} = start_watch(st, w, first_check: true)
      advisory = if g["state"] == "tripped", do: Guards.advisory_text(st, s["guard"], g)
      {{:ok, pid, w, advisory}, track(st, w, pid)}
    rescue
      e in ArgumentError -> {{:error, e.message}, st}
    end
  end

  defp can_wait!(st, s) do
    if s["template"] == "wait_session" and not is_function(Map.get(st.cfg, :session_status), 2),
      do: raise(ArgumentError, "kind wait_session: this hub cannot read sessions; use the session tools")
  end

  # a record-armed watch (records path) keeps the record's id
  defp watch_opts(st, %{watch_id: id}) when is_binary(id) do
    if Map.has_key?(st.armed, id), do: raise(ArgumentError, "id_taken: #{id} is armed")
    [sandboxed: st.cfg.sandboxed, id: id]
  end

  defp watch_opts(st, _caller), do: [sandboxed: st.cfg.sandboxed]

  @doc false
  def restore(st, rows, guard_rows, wake_rows) do
    st = Guards.restore_guards(st, guard_rows)
    t = now(st)
    # held wakes of a pre-queue row are batched like any other, the row's copy is cleared once the command is saved
    st =
      Enum.reduce(Restore.held(rows, t) ++ Restore.outbox(st, rows, wake_rows, t), st, fn {o, is}, st ->
        Wakes.buffer(st, o, is)
      end)

    {counts, st} = carryover(st, rows, t)
    st = Map.put(st, :carryover, counts)
    {{:ok, counts.started}, st}
  end

  @doc false
  def lookup(st, id_or_name) do
    hit =
      Enum.find(st.armed, fn {id, _} -> id == id_or_name end) ||
        Enum.find(st.armed, fn {_, a} -> a.name == id_or_name end)

    (hit && elem(hit, 1).pid) || nil
  end

  # slots are held per watch pid (monitored), so a watch that dies mid-check gives its slot back (bug review MED)
  @doc false
  def acquire(st, pid) do
    slots = Map.get(st, :slots, %{})

    cond do
      # a grant whose reply the watch missed (call timeout): it still holds this one
      Map.has_key?(slots, pid) ->
        {true, st}

      map_size(slots) >= st.cfg.max_parallel ->
        {false, st}

      true ->
        ref = Process.monitor(pid)
        slots = Map.put(slots, pid, ref)
        {true, Map.merge(st, %{slots: slots, inflight: map_size(slots)})}
    end
  end

  @doc false
  def hub_up(st, up) do
    t = now(st)
    st = if up and st.hub_down and st.hub_was_live, do: %{st | hub_up_at: t}, else: st
    st = if up, do: %{st | hub_was_live: true}, else: st
    %{st | hub_down: not up and st.hub_was_live}
  end

  @doc false
  def untrack(st, id), do: %{st | armed: Map.delete(st.armed, id)}

  @doc false
  def beat(st, pid, w) do
    case st.armed[w["id"]] do
      %{pid: ^pid} = a -> put_in(st.armed[w["id"]], %{a | w: w, due: due(w), owner: w["owner"] || a.owner})
      _ -> st
    end
  end

  # the owner session ended: its watches stop
  @doc false
  def owner_ended(st, owner, why) do
    for {_id, %{owner: ^owner, pid: pid}} <- st.armed, do: GenServer.cast(pid, {:owner_ended, why})
    st
  end

  @doc false
  def tick(st) do
    t = now(st)

    st =
      if st.last_tick > 0 and t - st.last_tick > @tick_lag_ms,
        do: %{
          st
          | lag_until: t + @infra_window_ms,
            lag_why: "the root was blocked for #{round((t - st.last_tick) / 1000)} s"
        },
        else: st

    Process.send_after(self(), :tick, st.cfg.tick_ms)

    %{st | last_tick: t}
    |> Guards.expire_guards()
    |> sweep_overdue(t)
    |> OwnerSweep.maybe_start()
    |> checkpoint(t)
    |> Wakes.resubmit()
  end

  @doc false
  def down(st, pid, reason) do
    st = free_slot(st, pid)
    {gone, armed} = Enum.split_with(st.armed, fn {_, a} -> a.pid == pid end)
    st = %{st | armed: Map.new(armed)}

    case {gone, reason} do
      {[{id, a}], r} when r not in [:normal, :shutdown] and not (is_tuple(r) and elem(r, 0) == :shutdown) ->
        why =
          if Map.get(a, :killing),
            do: "it stopped checking (no heartbeat)",
            else: "watch process crashed: #{Core.truncate(inspect(r), 200)}"

        case restart(st, id, a, why) do
          {:ok, st} -> st
          {:error, st} -> removed(st, id, a, why)
        end

      _ ->
        st
    end
  end

  # every checkpoint_ms (default 10 min), each armed watch that checked since its last checkpoint records its live
  # state, so a node restart resumes its counters, progress samples and clocks instead of starting over
  def checkpoint(st, t) do
    every = Map.get(st.cfg, :checkpoint_ms, 600_000)

    Enum.reduce(st.armed, st, fn {id, a}, st ->
      w = a[:w]
      last = is_map(w) && get_in(w, ["checks", "last_at"])

      if is_map(w) and w["state"] == "armed" and last != a[:ckpt_last] and t - (a[:ckpt_at] || 0) >= every do
        emit(
          st,
          "watch.event",
          a.owner,
          %{"watch" => id, "kind" => "checkpoint", "state" => Core.checkpoint(w, t)},
          nil
        )

        update_in(st.armed[id], &Map.merge(&1, %{ckpt_at: t, ckpt_last: last}))
      else
        st
      end
    end)
  end

  def removed(st, id, a, why) do
    emit(st, "watch.removed", a.owner, %{"watch" => id, "reason" => why, "by" => "system"}, "watch #{a.name} removed")
    w = %{"id" => id, "name" => a.name, "owner" => a.owner, "spec" => %{}}

    Wakes.buffer(st, a.owner, [
      %{
        id: id,
        kind: "error",
        w: w,
        text:
          "Watch #{a.name} (#{id}) stopped unexpectedly (#{why}). Re-register it with hub_watch if it is still needed."
      }
    ])
  end

  def free_slot(st, pid) do
    case Map.pop(Map.get(st, :slots, %{}), pid) do
      {nil, _} ->
        st

      {ref, slots} ->
        Process.demonitor(ref, [:flush])
        Map.merge(st, %{slots: slots, inflight: map_size(slots)})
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

              {bump(c, :failed, w["id"]),
               close(st, w, "could not be restarted after the hub restart (#{inspect(e, limit: 3)})")}
          end

        {:close, w, why} ->
          {bump(c, :closed, w["id"]), close(st, w, why)}
      end
    end)
  end

  defp bump(c, k, id), do: c |> Map.update!(k, &(&1 + 1)) |> update_in([:ids, k], &[id | &1])

  defp close(st, w, why) do
    reason = "closed at hub restart: " <> why

    emit(
      st,
      "watch.removed",
      w["owner"],
      %{"watch" => w["id"], "reason" => reason, "by" => "system"},
      "watch #{w["name"]} closed"
    )

    Wakes.queue_wake(st, w, "closed", reason <> ". Re-register it with hub_watch if you still need it.", nil, nil)
  end

  defp track(st, w, pid) do
    Process.monitor(pid)
    put_in(st.armed[w["id"]], %{name: w["name"], owner: w["owner"], pid: pid, w: w, due: nil})
  end

  # when the next heartbeat is overdue: the next check time plus the check's own interval and timeout, plus slack
  # for a full parallel budget
  # A watch paused with its archived topic schedules no check and no heartbeat, so it has no deadline:
  # next_at is stale by then and the sweep would kill and remove it as overdue.
  defp due(%{"paused_by" => by}) when not is_nil(by), do: nil

  defp due(w) do
    s = w["spec"] || %{}

    if is_integer(w["checks"]["next_at"]),
      do: w["checks"]["next_at"] + round(((s["every"] || 60) + (s["timeout"] || 120)) * 1000) + @overdue_slack_ms
  end

  # a live watch that stopped checking (a hung check, a lost timer) is killed; the DOWN handler restarts it
  def sweep_overdue(st, t) do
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

          emit(
            st,
            "watch.event",
            a.owner,
            %{"watch" => id, "kind" => "restarted", "digest" => Core.truncate("restarted after #{why}", 200)},
            nil
          )

          {:ok, track(%{st | restarts: Map.put(st.restarts, id, recent ++ [t])}, w, pid)}

        _ ->
          {:error, st}
      end
    else
      {:error, st}
    end
  end
end
