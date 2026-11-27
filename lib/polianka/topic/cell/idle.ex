defmodule Polianka.Topic.Cell.Idle do
  @moduledoc """
  Idle watcher of a topic cell (step 20), last child of `Topic.Cell`. Read-only except for the stop.

    * heap compaction is the server's own `hibernate_after` (`:hibernate_after_ms`, 60 s, set where the server starts);
    * with flag `:topic_idle_stop` on, after `:topic_idle_stop_ms` (30 min) idle, no holder
      (`Topic.Idle`) and a fresh checkpoint, it asks the server to stop (`:idle_stop`) and ends the cell.
      The next read or event starts the topic again from its checkpoint.
  """
  use GenServer
  alias Polianka.Topic.Idle

  @vsn 2
  # reductions a server may spend per tick on its own housekeeping timers and still count as idle
  @quiet 1_000

  # vsn 2: struct (vsn 1 was a plain map with the same fields)
  defmodule State do
    @moduledoc false
    @enforce_keys [:topic, :cell]
    defstruct [:topic, :cell, last: nil, idle_ms: 0]
  end

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Idle timings in ms: `%{tick, stop}`; tests override through the app env."
  def timings do
    %{tick: Polianka.Config.get(:topic_idle_tick_ms), stop: Polianka.Config.get(:topic_idle_stop_ms)}
  end

  @impl true
  def init(opts) do
    Process.send_after(self(), :tick, timings().tick)
    topic = Keyword.fetch!(opts, :topic)
    # a server that ends normally (stopped by a caller) ends the cell too: nothing is left to serve
    if pid = Polianka.Topic.whereis(topic), do: Process.monitor(pid)
    {:ok, %State{topic: topic, cell: parent()}}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, migrate(st)}

  defp migrate(%State{} = st), do: st
  defp migrate(st) when is_map(st), do: struct(State, st)

  defp parent, do: List.first(Process.get(:"$ancestors", []))

  @impl true
  def handle_info(:tick, st) do
    t = timings()
    Process.send_after(self(), :tick, t.tick)
    {:noreply, tick(st, t)}
  end

  def handle_info({:DOWN, _, :process, _, why}, st) when why in [:normal, :shutdown] do
    cell = st.cell
    Task.start(fn -> DynamicSupervisor.terminate_child(Polianka.Topics, cell) end)
    {:noreply, st}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp tick(st, t) do
    with pid when is_pid(pid) <- Polianka.Topic.whereis(st.topic),
         [reductions: r, message_queue_len: 0] <- Process.info(pid, [:reductions, :message_queue_len]) do
      if is_integer(st.last) and r - st.last < @quiet,
        do: idle(%{st | last: r, idle_ms: st.idle_ms + t.tick}, t),
        else: %{st | last: r, idle_ms: 0}
    else
      _ -> %{st | idle_ms: 0}
    end
  end

  defp idle(st, t) do
    if st.idle_ms >= t.stop and Polianka.Flags.on?(st.topic, :topic_idle_stop), do: try_stop(st), else: st
  end

  # the server stops itself (checkpoint in terminate) only when nothing holds it; the cell ends with it
  # (auto_shutdown). The explicit end stays for cells started before that (their supervisor kept the old flags)
  defp try_stop(st) do
    with [] <- Idle.external_holders(st.topic),
         :stopped <- call_stop(st.topic) do
      cell = st.cell
      Task.start(fn -> DynamicSupervisor.terminate_child(Polianka.Topics, cell) end)
      st
    else
      _ -> %{st | idle_ms: 0}
    end
  end

  defp call_stop(topic) do
    case Polianka.Topic.whereis(topic) do
      pid when is_pid(pid) -> GenServer.call(pid, :idle_stop, 5_000)
      _ -> :gone
    end
  catch
    :exit, _ -> :gone
  end
end
