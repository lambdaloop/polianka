defmodule Polianka.Jcode.LaunchGate do
  @moduledoc """
  Caps how many jcode daemons launch at once, new sessions first.

  A jcode server needs several CPU-seconds to come up (provider detection,
  credentials). Booting 150 together on a shared host stretches every boot
  past the bridge's own readiness timeout and the sessions then fail, back off
  and retry together again. One spawn (the `setsid -f` that starts the daemon, with
  the sandbox spec already built) holds one slot, released as soon as the process
  is started: the wait for its socket happens outside the gate.

  A caller waits at most `launch_gate_timeout_ms` (default 60 s) for a slot, then
  gets `{:error, :gate_busy}` instead of waiting forever.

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

  alias Polianka.TopicNode.Slots

  @default_slots 16
  @default_relaunch_slots 4
  @default_timeout_ms 60_000
  @vsn 3

  defmodule State do
    @moduledoc false
    # held: monitor ref => {pid, kind}; q: waiting starts, rq: waiting relaunches ({ref, from} each)
    @enforce_keys [:slots, :q]
    defstruct [:slots, :q, vsn: 3, held: %{}, rq: :queue.new(), relaunch_slots: 4]
  end

  # `name: false` starts an unnamed gate (tests): its pid is then the gate argument of the other functions
  def start_link(opts \\ []) do
    gen = if opts[:name] == false, do: [], else: [name: opts[:name] || __MODULE__]
    GenServer.start_link(__MODULE__, opts, gen)
  end

  @doc """
  Run `fun` once a slot for `kind` (`:start` or `:relaunch`) is free; returns `{waited_ms, fun's result}`.
  Without the gate process it runs at once. When no slot frees within `timeout_ms` (config
  `launch_gate_timeout_ms`, default 60 s) `fun` does not run and the result is `{waited_ms, {:error, :gate_busy}}`.
  """
  def run_timed(fun, gate \\ __MODULE__, kind \\ :start, timeout_ms \\ nil)
      when is_function(fun, 0) and kind in [:start, :relaunch] do
    if up?(gate) do
      t0 = System.monotonic_time(:millisecond)
      limit = timeout_ms || Polianka.Config.get(:launch_gate_timeout_ms) || @default_timeout_ms

      case GenServer.call(gate, {:acquire, kind, limit}, limit + 5_000) do
        ref when is_reference(ref) ->
          waited = System.monotonic_time(:millisecond) - t0
          if waited > 2000, do: Logger.warning("launch gate: a #{kind} waited #{waited} ms for a launch slot")

          try do
            {waited, Slots.with_slot(:launch, Polianka.Config.get(:test_launch_slots) || @default_slots, limit, fun)}
          after
            GenServer.cast(gate, {:release, ref})
          end

        {:error, :gate_busy} = busy ->
          waited = System.monotonic_time(:millisecond) - t0
          Logger.warning("launch gate: a #{kind} gave up after #{waited} ms without a launch slot")
          {waited, busy}
      end
    else
      {0, fun.()}
    end
  end

  defp up?(gate) when is_pid(gate), do: Process.alive?(gate)
  defp up?(gate), do: Process.whereis(gate) != nil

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
  def handle_call({:acquire, kind, timeout}, {pid, _} = from, st) do
    mon = Process.monitor(pid)
    if is_integer(timeout), do: Process.send_after(self(), {:expire, mon}, timeout)
    {:noreply, st |> enqueue(kind, {mon, from}) |> grant()}
  end

  def handle_call({:acquire, kind}, from, st), do: handle_call({:acquire, kind, :infinity}, from, st)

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

  # a waiter whose slot did not come in time is told busy; a mon that is held (or gone) is left alone
  def handle_info({:expire, mon}, st) do
    {gone, st} =
      Enum.reduce([:q, :rq], {[], st}, fn key, {gone, st} ->
        {hit, keep} = st |> Map.fetch!(key) |> :queue.to_list() |> Enum.split_with(fn {m, _} -> m == mon end)
        {gone ++ hit, Map.put(st, key, :queue.from_list(keep))}
      end)

    for {m, from} <- gone do
      Process.demonitor(m, [:flush])
      GenServer.reply(from, {:error, :gate_busy})
    end

    {:noreply, st}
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
