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
  A flushed batch is one command in the topic's `Polianka.Commands.Queue` (retry, backoff, the 24 h deadline and the
  parking of wakes for an away owner are the queue's). The open commands are `Polianka.Watches.WakeRows`, so a
  restarted hub or node submits them again. `owner_resumed` releases the parked wakes of that owner.
  """
  use GenServer
  alias Polianka.Commands.Queue
  alias Polianka.Watches.Hub.{Armed, Guards, OwnerSweep, RecordsLink, Snapshot, Wakes}
  alias Polianka.Watches.Restore

  @vsn 4

  # vsn 4: struct (vsn 3 was a plain map with the same fields; `carryover` was added by the restore on demand)
  defmodule State do
    @moduledoc false
    @enforce_keys [:cfg, :name, :dsup]
    defstruct cfg: nil,
              name: nil,
              store: nil,
              dsup: nil,
              armed: %{},
              guards: %{},
              wakes: %{},
              persisted: nil,
              wake_buf: %{},
              paused: false,
              inflight: 0,
              slots: %{},
              hub_down: false,
              hub_up_at: 0,
              hub_was_live: false,
              last_tick: 0,
              lag_until: 0,
              lag_why: "",
              restarts: %{},
              carryover: nil
  end

  defdelegate advisory_text(st, group, g), to: Guards
  defdelegate hard_text(st, group, g), to: Guards
  defdelegate setup_reason(w, r), to: Guards

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @impl true
  def init(opts) do
    cfg = opts |> Keyword.fetch!(:cfg) |> Map.put_new(:topic, inspect(opts[:name] || "hub"))
    Process.send_after(self(), :tick, cfg.tick_ms)
    store = opts[:store]
    saved = (store && Agent.get(store, & &1)) || %{}

    # after a Hub crash the watches survive under the DynamicSupervisor: re-monitor them, keep guards and the batches
    armed =
      for {id, a} <- Map.get(saved, :armed, %{}), Process.alive?(a.pid), into: %{} do
        Process.monitor(a.pid)
        {id, Map.merge(%{w: nil, due: nil}, a)}
      end

    st = %State{
      cfg: cfg,
      name: opts[:name] || self(),
      store: store,
      dsup: Keyword.fetch!(opts, :dsup),
      armed: armed,
      guards: Map.get(saved, :guards, %{})
    }

    {:ok, persist(Wakes.reopen(st, saved))}
  end

  @impl true
  def code_change(_old, st, _extra) do
    # `moved` reads the keys of the vsn 2 map (pending, retrying, tsup): it runs before the struct drops them
    {st, moved} = st |> plain() |> then(&Map.merge(Map.from_struct(struct(State)), &1)) |> Restore.moved()
    {:ok, Enum.reduce(moved, struct(State, st), fn {o, is}, st -> Wakes.buffer(st, o, is) end)}
  end

  defp plain(st), do: Map.delete(st, :__struct__)

  @impl true
  def handle_call(msg, from, st) do
    case do_call(msg, from, st) do
      {:reply, r, st} -> {:reply, r, persist(st)}
    end
  end

  @impl true
  def handle_cast({:cmd_result, _, %{"id" => id, "ok" => ok} = r}, st),
    do: {:noreply, persist(Wakes.cmd_done(st, id, ok, r["final"]))}

  def handle_cast({:cmd_held, id}, st), do: {:noreply, persist(Wakes.cmd_held(st, id))}

  def handle_cast(msg, st),
    do:
      (
        {:noreply, st} = do_cast(msg, st)
        {:noreply, persist(st)}
      )

  @impl true
  def handle_info(msg, st),
    do:
      (
        {:noreply, st} = do_info(msg, st)
        {:noreply, persist(st)}
      )

  # survives a Hub restart (the Store is started before the Hub under rest_for_one)
  defp persist(%{store: nil} = st), do: st

  defp persist(st) do
    snap = Snapshot.of(st)
    if snap != st.persisted, do: write(st.store, st.persisted, snap)
    %{st | persisted: snap}
  end

  # the first write after a start replaces what the Store held; later ones send only the entries that changed
  defp write(store, nil, snap), do: Agent.update(store, fn _ -> snap end)

  defp write(store, old, snap) do
    delta = Snapshot.delta(old, snap)
    Agent.update(store, &Snapshot.patch(&1, delta))
  end

  # ------------------------------------------------------------------ calls

  def do_call({:register, spec, caller}, _from, st), do: reply(Armed.register(st, spec, caller))
  def do_call({:restore, rows, guard_rows}, from, st), do: do_call({:restore, rows, guard_rows, []}, from, st)

  def do_call({:restore, rows, guard_rows, wake_rows}, _from, st),
    do: reply(Armed.restore(st, rows, guard_rows, wake_rows))

  def do_call(:cfg, _from, st), do: {:reply, st.cfg, st}
  def do_call({:records_reports, id}, _from, st), do: {:reply, RecordsLink.reports(st, id), st}
  def do_call(:carryover, _from, st), do: {:reply, Map.get(st, :carryover), st}
  def do_call({:lookup, id_or_name}, _from, st), do: {:reply, Armed.lookup(st, id_or_name), st}
  def do_call(:armed, _from, st), do: {:reply, Enum.map(st.armed, fn {id, a} -> {id, a.pid} end), st}
  def do_call(:acquire, {pid, _}, st), do: reply(Armed.acquire(st, pid))
  # a watch ended (done/failed/expired): guard accounting, returns the trigger text to use
  def do_call({:end_guard, w, state, r, trigger}, _from, st), do: reply(Guards.end_guard(st, w, state, r, trigger))
  def do_call({:reset_guard, group, by}, _from, st), do: reset_guard(st, group, by)

  def do_call(:guards, _from, st),
    do:
      (
        st = Guards.expire_guards(st)
        {:reply, st.guards, st}
      )

  def do_call({:tripped_for, cmd}, _from, st),
    do:
      (
        st = Guards.expire_guards(st)
        {:reply, Guards.tripped_for(st, cmd), st}
      )

  def do_call({:submit_verdict, cmd, node}, _from, st), do: reply(Guards.submit_verdict(st, cmd, node))

  def do_call({:on_diagnosis, node, type, manager?}, _from, st) when type in ["fact", "dead_end"],
    do: {:reply, :ok, Guards.on_diagnosis(st, node, type, manager?)}

  def do_call({:on_diagnosis, _, _, _}, _from, st), do: {:reply, :ok, st}
  def do_call({:hub_up, up}, _from, st), do: {:reply, :ok, Armed.hub_up(st, up)}
  def do_call({:untrack, id}, _from, st), do: {:reply, :ok, Armed.untrack(st, id)}

  defp reply({r, st}), do: {:reply, r, st}

  defp reset_guard(st, group, by) do
    st = Guards.do_reset(st, group, by)
    {:reply, st.guards[group], st}
  end

  def do_cast({:queue_wake, w, kind, digest, pid}, st), do: do_cast({:queue_wake, w, kind, digest, pid, nil}, st)

  def do_cast({:queue_wake, w, kind, digest, pid, wid}, st),
    do: {:noreply, st |> Wakes.queue_wake(w, kind, digest, pid, wid) |> RecordsLink.woke(w["owner"])}

  # records path: watch reports for the reconciler, which reads and acks them
  def do_cast({:records_report, id, rep}, st), do: {:noreply, RecordsLink.report(st, id, rep)}
  def do_cast({:records_runner, pid}, st), do: {:noreply, RecordsLink.runner(st, pid)}
  def do_cast({:records_ack, id, what}, st), do: {:noreply, RecordsLink.ack(st, id, what)}
  # an ack cast by a reconciler pass from before the switch retired
  def do_cast({:records_ack, id, what, _mode}, st), do: {:noreply, RecordsLink.ack(st, id, what)}

  def do_cast({:beat, pid, w}, st), do: {:noreply, Armed.beat(st, pid, w)}
  def do_cast({:untrack, id}, st), do: {:noreply, Armed.untrack(st, id)}
  def do_cast({:release, pid}, st), do: {:noreply, Armed.free_slot(st, pid)}
  # pre-slot callers (hot upgrade): nothing to match, keep the count consistent
  def do_cast(:release, st), do: {:noreply, st}
  def do_cast({:owner_ended, owner, why}, st), do: {:noreply, Armed.owner_ended(st, owner, why)}

  # archive (on = true) pauses every armed watch of the topic and holds its wakes; unarchive resumes them and flushes
  def do_cast({:topic_pause, true, why}, st) do
    for {_, a} <- st.armed, is_pid(a.pid), do: GenServer.cast(a.pid, {:pause, why})
    {:noreply, %{st | paused: true}}
  end

  def do_cast({:topic_pause, false, why}, st) do
    for {_, a} <- st.armed, is_pid(a.pid), do: GenServer.cast(a.pid, {:resume, why})
    {:noreply, Wakes.flush_all(%{st | paused: false})}
  end

  # the owner session resumed: deliver the wakes held for it
  def do_cast({:owner_resumed, owner}, st) do
    Queue.release(st.cfg.topic, owner)
    {:noreply, st}
  end

  def do_info(:tick, st), do: {:noreply, st |> Armed.tick() |> RecordsLink.tick()}
  def do_info(:sweep, st), do: {:noreply, Armed.sweep_overdue(st, st.cfg.now.())}
  def do_info(:checkpoint, st), do: {:noreply, Armed.checkpoint(st, st.cfg.now.())}
  def do_info({:flush, owner}, st), do: {:noreply, Wakes.flush(st, owner)}
  def do_info({:owner_states, states}, st), do: {:noreply, OwnerSweep.result(st, states)}
  def do_info({:DOWN, _, :process, pid, reason}, st), do: {:noreply, Armed.down(st, pid, reason)}
  def do_info(_, st), do: {:noreply, st}
end
