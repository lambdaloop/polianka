defmodule Polianka.Jcode.LaunchGate do
  @moduledoc """
  Caps how many jcode daemons boot at once.

  A jcode server needs several CPU-seconds to come up (provider detection,
  credentials). Booting 150 together on a shared host stretches every boot
  past the bridge's own readiness timeout and the sessions then fail, back off
  and retry together again. Launches wait here in arrival order; the boot of one
  daemon (spawn until its socket answers) holds one slot.

  The slot count is `config :polianka, :test_launch_slots` (default 16). A holder
  that dies frees its slot, a waiter that dies leaves the queue.
  """
  use GenServer
  require Logger

  @default_slots 16
  @vsn 2

  defmodule State do
    @moduledoc false
    @enforce_keys [:slots, :q]
    defstruct [:slots, :q, vsn: 2, held: %{}]
  end

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)

  @doc "Run `fun` once a boot slot is free. Without the gate process it runs at once."
  def run(fun, gate \\ __MODULE__) when is_function(fun, 0) do
    if Process.whereis(gate) do
      t0 = System.monotonic_time(:millisecond)
      ref = GenServer.call(gate, :acquire, :infinity)
      waited = System.monotonic_time(:millisecond) - t0
      if waited > 2000, do: Logger.warning("launch gate: waited #{waited} ms for a boot slot")

      try do
        fun.()
      after
        GenServer.cast(gate, {:release, ref})
      end
    else
      fun.()
    end
  end

  @doc false
  def state(gate \\ __MODULE__), do: GenServer.call(gate, :state, 5_000)

  @impl true
  def init(opts) do
    slots = opts[:slots] || (Polianka.Config.get(:test_launch_slots) || @default_slots)
    {:ok, %State{slots: max(slots, 1), q: :queue.new()}}
  end

  @impl true
  def handle_call(:acquire, {pid, _} = from, st) do
    mon = Process.monitor(pid)

    if map_size(st.held) < st.slots do
      GenServer.reply(from, mon)
      {:noreply, %{st | held: Map.put(st.held, mon, pid)}}
    else
      {:noreply, %{st | q: :queue.in({mon, from}, st.q)}}
    end
  end

  def handle_call(:state, _from, st),
    do: {:reply, %{held: map_size(st.held), queued: :queue.len(st.q), slots: st.slots}, st}

  @impl true
  def handle_cast({:release, mon}, st) do
    Process.demonitor(mon, [:flush])
    {:noreply, st |> free(mon) |> grant()}
  end

  @impl true
  def handle_info({:DOWN, mon, :process, _pid, _why}, st) do
    q = :queue.filter(fn {m, _} -> m != mon end, st.q)
    {:noreply, %{st | q: q} |> free(mon) |> grant()}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  defp free(st, mon), do: %{st | held: Map.delete(st.held, mon)}

  defp grant(st) do
    with true <- map_size(st.held) < st.slots, {{:value, {mon, from}}, q} <- :queue.out(st.q) do
      GenServer.reply(from, mon)
      {pid, _} = from
      grant(%{st | q: q, held: Map.put(st.held, mon, pid)})
    else
      _ -> st
    end
  end

  @impl true
  def code_change(_old, %State{} = st, _extra), do: {:ok, %{st | vsn: @vsn}}
  def code_change(_old, %{} = st, _extra), do: {:ok, struct(State, Map.put(st, :vsn, @vsn))}
end
