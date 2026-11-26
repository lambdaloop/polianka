defmodule Polianka.Topic.Cell.Idle do
  @moduledoc """
  Idle watcher of a topic cell (step 20), last child of `Topic.Cell`. Read-only except for the stop.

    * after `:topic_idle_gc_ms` (60 s) without the server doing any work (no reductions) it compacts the
      server's heap with a garbage collection (same effect as `:hibernate`, no change to the server's callbacks);
    * with flag `:topic_idle_stop` on, after `:topic_idle_stop_ms` (30 min) idle, no holder
      (`Topic.Idle`) and a fresh checkpoint, it asks the server to stop (`:idle_stop`) and ends the cell.
      The next read or event starts the topic again from its checkpoint.
  """
  use GenServer
  alias Polianka.Topic.Idle

  @vsn 1
  # reductions a server may spend per tick on its own housekeeping timers and still count as idle
  @quiet 1_000

  def child_spec(opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :permanent}
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Idle timings in ms: `%{tick, gc, stop}`; tests override through the app env."
  def timings do
    %{tick: env(:topic_idle_tick_ms, 5_000), gc: env(:topic_idle_gc_ms, 60_000), stop: env(:topic_idle_stop_ms, 1_800_000)}
  end

  defp env(k, d), do: Application.get_env(:polianka, k, d)

  @impl true
  def init(opts) do
    Process.send_after(self(), :tick, timings().tick)
    {:ok, %{topic: Keyword.fetch!(opts, :topic), cell: parent(), last: nil, idle_ms: 0, gc: false}}
  end

  defp parent, do: List.first(Process.get(:"$ancestors", []))

  @impl true
  def handle_info(:tick, st) do
    t = timings()
    Process.send_after(self(), :tick, t.tick)
    {:noreply, tick(st, t)}
  end

  def handle_info(_, st), do: {:noreply, st}

  defp tick(st, t) do
    with pid when is_pid(pid) <- Polianka.Topic.whereis(st.topic),
         [reductions: r, message_queue_len: 0] <- Process.info(pid, [:reductions, :message_queue_len]) do
      if is_integer(st.last) and r - st.last < @quiet, do: idle(%{st | last: r, idle_ms: st.idle_ms + t.tick}, pid, t), else: %{st | last: r, idle_ms: 0, gc: false}
    else
      _ -> %{st | idle_ms: 0}
    end
  end

  defp idle(st, pid, t) do
    st = if st.idle_ms >= t.gc and not st.gc, do: (:erlang.garbage_collect(pid); %{st | gc: true}), else: st
    if st.idle_ms >= t.stop and Polianka.Flags.on?(st.topic, :topic_idle_stop), do: try_stop(st), else: st
  end

  # the server stops itself (checkpoint in terminate) only when nothing holds it; then the cell is ended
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
