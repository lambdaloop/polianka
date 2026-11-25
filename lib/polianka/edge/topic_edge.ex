defmodule Polianka.Edge.TopicEdge do
  @moduledoc """
  Per-topic serializer of edge work (step 10, flag `:topic_edge`), one `:temporary` process per topic under
  `Polianka.Edge.Topics`. `run/3` executes a fun in order after the topic's earlier `run/3` funs; `io/4` starts a
  keyed slow job without blocking the serializer (one job per key at a time). Topic A being blocked never delays
  topic B: they are different processes. Funs run in `Polianka.Tasks` children, so a crash is an error reply.
  """
  use GenServer, restart: :temporary

  @vsn 1
  @call_ms 15_000

  def sup, do: Polianka.Edge.Topics

  @doc "Run `fun` in the topic's order; `{:ok, result}` or `{:error, reason}`."
  def run(topic, fun, timeout \\ @call_ms) when is_function(fun, 0) do
    with {:ok, pid} <- ensure(topic), do: GenServer.call(pid, {:run, fun}, timeout)
  catch
    :exit, e -> {:error, {:exit, e}}
  end

  @doc "Start `fun` as the io job `key`; `:busy` while the same key still runs. Returns at once."
  def io(topic, key, fun, timeout \\ @call_ms) when is_function(fun, 0) do
    with {:ok, pid} <- ensure(topic), do: GenServer.call(pid, {:io, key, fun}, timeout)
  catch
    :exit, e -> {:error, {:exit, e}}
  end

  def whereis(topic) do
    case Registry.lookup(Polianka.Registry, {:topic_edge, topic}) do
      [{pid, _}] -> pid
      _ -> nil
    end
  end

  defp ensure(topic) do
    cond do
      pid = whereis(topic) -> {:ok, pid}
      Process.whereis(sup()) == nil -> {:error, :no_supervisor}
      true ->
        case DynamicSupervisor.start_child(sup(), {__MODULE__, topic}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          other -> {:error, other}
        end
    end
  end

  def start_link(topic), do: GenServer.start_link(__MODULE__, topic, name: {:via, Registry, {Polianka.Registry, {:topic_edge, topic}}})

  @impl true
  def init(topic), do: {:ok, %{topic: topic, io: %{}}}

  @impl true
  def handle_call({:run, fun}, _from, st) do
    t0 = System.monotonic_time(:microsecond)
    r = attempt(fun)
    :telemetry.execute([:polianka, :edge, :topic_edge, :msg], %{us: System.monotonic_time(:microsecond) - t0}, %{topic: st.topic, tag: :run})
    {:reply, r, st}
  end

  def handle_call({:io, key, fun}, _from, st) do
    if Map.has_key?(st.io, key) do
      {:reply, :busy, st}
    else
      task = Task.Supervisor.async_nolink(Polianka.Tasks, fun)
      {:reply, :ok, %{st | io: Map.put(st.io, key, task.ref)}}
    end
  end

  @impl true
  def handle_info({ref, _result}, st) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(st, ref)}
  end

  def handle_info({:DOWN, ref, :process, _, _}, st), do: {:noreply, done(st, ref)}
  def handle_info(_, st), do: {:noreply, st}

  defp done(st, ref), do: %{st | io: Map.reject(st.io, fn {_, r} -> r == ref end)}

  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, why -> {:error, {kind, why}}
  end
end
