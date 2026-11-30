defmodule Polianka.Jcode.LaunchGate do
  @moduledoc """
  Caps how many jcode daemons launch at once, new sessions first.

  A jcode server needs several CPU-seconds to come up (provider detection,
  credentials). Booting 150 together on a shared host stretches every boot
  past the bridge's own readiness timeout and the sessions then fail, back off
  and retry together again. One launch (its sandbox spec, then the spawn until
  the socket answers) holds one slot.

  Two kinds wait here, each in arrival order: `:start` (a session's first
  daemon) and `:relaunch` (a run that had a daemon before: access or stale
  sandbox relaunches, crash restarts). A free slot goes to a waiting start
  first, and at most `relaunch_slots` (config `launch_relaunch_slots`, default 4) relaunches hold slots at
  once, so a wave of relaunches never queues a new session behind it.

  The slot count is `config :polianka, :test_launch_slots` (default 16). A holder
  that dies frees its slot, a waiter that dies leaves the queue.
  """
  use GenServer
  require Logger

  @default_slots 16
  @default_relaunch_slots 4
  @vsn 3

  defmodule State do
    @moduledoc false
    # held: monitor ref => {pid, kind}; q: waiting starts, rq: waiting relaunches ({ref, from} each)
    @enforce_keys [:slots, :q]
    defstruct [:slots, :q, vsn: 3, held: %{}, rq: :queue.new(), relaunch_slots: 4]
  end

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc """
  Run `fun` once a slot for `kind` (`:start` or `:relaunch`) is free; returns `{waited_ms, fun's result}`.
  Without the gate process it runs at once.
  """
  def run_timed(fun, gate \\ __MODULE__, kind \\ :start) when is_function(fun, 0) and kind in [:start, :relaunch] do
    if Process.whereis(gate) do
      t0 = System.monotonic_time(:millisecond)
      ref = GenServer.call(gate, {:acquire, kind}, :infinity)
      waited = System.monotonic_time(:millisecond) - t0
      if waited > 2000, do: Logger.warning("launch gate: a #{kind} waited #{waited} ms for a launch slot")

      try do
        {waited, fun.()}
      after
        GenServer.cast(gate, {:release, ref})
      end
    else
      {0, fun.()}
    end
  end

  @doc "Run `fun` once a slot for `kind` is free. Without the gate process it runs at once."
  def run(fun, gate \\ __MODULE__, kind \\ :start), do: run_timed(fun, gate, kind) |> elem(1)

  @doc false
  def state(gate \\ __MODULE__), do: GenServer.call(gate, :state, 5_000)

  @impl true
  def init(opts) do
    slots = max(opts[:slots] || (Polianka.Config.get(:test_launch_slots) || @default_slots), 1)
    relaunch = opts[:relaunch_slots] || Polianka.Config.get(:launch_relaunch_slots) || @default_relaunch_slots
    {:ok, %State{slots: slots, q: :queue.new(), rq: :queue.new(), relaunch_slots: relaunch |> min(slots) |> max(1)}}
  end

  @impl true
  def handle_call({:acquire, kind}, {pid, _} = from, st) do
    mon = Process.monitor(pid)
    {:noreply, st |> enqueue(kind, {mon, from}) |> grant()}
  end

  # a caller from before the kinds (a hot-loaded old Daemon) is a start
  def handle_call(:acquire, from, st), do: handle_call({:acquire, :start}, from, st)

  def handle_call(:state, _from, st) do
    {:reply,
     %{
       held: map_size(st.held),
       queued: :queue.len(st.q) + :queue.len(st.rq),
       slots: st.slots,
       starts_queued: :queue.len(st.q),
       relaunches: relaunches(st),
       relaunches_queued: :queue.len(st.rq),
       relaunch_slots: st.relaunch_slots
     }, st}
  end

  @impl true
  def handle_cast({:release, mon}, st) do
    Process.demonitor(mon, [:flush])
    {:noreply, st |> free(mon) |> grant()}
  end

  @impl true
  def handle_info({:DOWN, mon, :process, _pid, _why}, st) do
    drop = &:queue.filter(fn {m, _} -> m != mon end, &1)
    {:noreply, %{st | q: drop.(st.q), rq: drop.(st.rq)} |> free(mon) |> grant()}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  defp enqueue(st, :start, w), do: %{st | q: :queue.in(w, st.q)}
  defp enqueue(st, :relaunch, w), do: %{st | rq: :queue.in(w, st.rq)}

  defp free(st, mon), do: %{st | held: Map.delete(st.held, mon)}

  defp relaunches(st), do: Enum.count(st.held, fn {_, {_, kind}} -> kind == :relaunch end)

  # a free slot goes to the oldest waiting start, else to the oldest relaunch while fewer than relaunch_slots run
  defp grant(st) do
    cond do
      map_size(st.held) >= st.slots -> st
      not :queue.is_empty(st.q) -> grant_next(st, :q, :start)
      not :queue.is_empty(st.rq) and relaunches(st) < st.relaunch_slots -> grant_next(st, :rq, :relaunch)
      true -> st
    end
  end

  defp grant_next(st, key, kind) do
    {{:value, {mon, {pid, _} = from}}, q} = :queue.out(Map.fetch!(st, key))
    GenServer.reply(from, mon)
    st |> Map.put(key, q) |> Map.update!(:held, &Map.put(&1, mon, {pid, kind})) |> grant()
  end

  # v2: the State struct, held mon => pid, one queue; v1: the same as a bare map. Every holder and waiter
  # then was a start
  @impl true
  def code_change(_old, %{} = st, _extra) do
    held = Map.new(Map.get(st, :held, %{}), fn {m, h} -> {m, upgrade_holder(h)} end)
    old = st |> Map.delete(:__struct__) |> Map.take([:slots, :q])

    {:ok,
     struct(State, old)
     |> Map.merge(%{
       vsn: @vsn,
       held: held,
       rq: Map.get(st, :rq) || :queue.new(),
       relaunch_slots: Map.get(st, :relaunch_slots) || min(@default_relaunch_slots, old.slots)
     })}
  end

  defp upgrade_holder({_pid, kind} = h) when kind in [:start, :relaunch], do: h
  defp upgrade_holder(pid), do: {pid, :start}
end
