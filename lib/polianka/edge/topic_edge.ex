defmodule Polianka.Edge.TopicEdge do
  @moduledoc """
  Per-topic serializer of edge work (step 10, flag `:topic_edge`), one `:temporary` process per topic under
  `Polianka.Edge.Topics`. `run/3` executes a fun in order after the topic's earlier `run/3` funs; `io/4` starts a
  keyed slow job through `Runtime.Slow.run_io` without blocking the serializer (one job per key, killed at its deadline). Topic A being blocked never delays
  topic B: they are different processes. Funs run in `Polianka.Tasks` children, so a crash is an error reply.
  """
  use GenServer
  alias Polianka.Edge.Runtime.Slow

  @vsn 1
  @call_ms 15_000

  def sup, do: Polianka.Edge.Topics

  @doc "Run `fun` in the topic's order; `{:ok, result}` or `{:error, reason}`."
  def run(topic, fun, timeout \\ @call_ms) when is_function(fun, 0), do: call(topic, {:run, fun}, timeout)

  @doc "Start `fun` as the io job `key`; `:busy` while the same key still runs. Returns at once."
  def io(topic, key, fun, deadline_ms \\ 30_000) when is_function(fun, 0), do: call(topic, {:io, key, fun, deadline_ms}, @call_ms)

  # the edge was just killed and its supervisor has not restarted it yet: look it up again (the call never ran)
  defp call(topic, msg, timeout, tries \\ 5) do
    with {:ok, pid} <- ensure(topic), do: GenServer.call(pid, msg, timeout)
  catch
    :exit, {:noproc, _} when tries > 0 ->
      Process.sleep(20)
      call(topic, msg, timeout, tries - 1)

    :exit, e ->
      {:error, {:exit, e}}
  end

  @doc "Start a temporary child (e.g. the topic's Hosts) under the topic's TopicSup, outside the runtime's links."
  def start_child(topic, spec) do
    with {:ok, _} <- ensure(topic),
         [{sup, _}] <- Registry.lookup(Polianka.Registry, {:topic_sup, topic}) do
      Supervisor.start_child(sup, Map.put(Supervisor.child_spec(spec, []), :restart, :temporary))
    else
      {:error, _} = e -> e
      _ -> {:error, :no_topic_sup}
    end
  end

  def whereis(topic) do
    case Registry.lookup(Polianka.Registry, {:topic_edge, topic}) do
      [{pid, _}] -> pid
      _ -> nil
    end
  end

  defp ensure(topic, tries \\ 20) do
    cond do
      pid = whereis(topic) -> {:ok, pid}
      Process.whereis(sup()) == nil -> {:error, :no_supervisor}
      tries == 0 -> {:error, :not_started}
      true ->
        case DynamicSupervisor.start_child(sup(), {Polianka.Edge.TopicSup, topic}) do
          {:ok, _} -> ensure(topic, tries - 1)
          {:error, {:already_started, _}} -> Process.sleep(5); ensure(topic, tries - 1)
          other -> {:error, other}
        end
    end
  end

  def start_link(topic), do: GenServer.start_link(__MODULE__, topic, name: {:via, Registry, {Polianka.Registry, {:topic_edge, topic}}})

  @impl true
  def init(topic), do: {:ok, %{topic: topic, io: %{}, server: self()}}

  @impl true
  def handle_call({:run, fun}, _from, st) do
    t0 = System.monotonic_time(:microsecond)
    r = attempt(fun)
    :telemetry.execute([:polianka, :edge, :topic_edge, :msg], %{us: System.monotonic_time(:microsecond) - t0}, %{topic: st.topic, tag: :run})
    {:reply, r, st}
  end

  def handle_call({:io, key, fun, deadline}, _from, st) do
    case Slow.run_io(st, key, fun, deadline) do
      {:started, st} -> {:reply, :ok, st}
      {:busy, st} -> {:reply, :busy, st}
    end
  end

  @impl true
  def handle_info({:io_done, key, _result}, st), do: {:noreply, elem(Slow.take(st, key), 1)}
  def handle_info({:io_deadline, key}, st), do: {:noreply, elem(Slow.expire(st, key), 1)}

  def handle_info({:DOWN, ref, :process, _, _}, st) do
    case Slow.down(st, ref) do
      {_key, _entry, st} -> {:noreply, st}
      nil -> {:noreply, st}
    end
  end

  def handle_info(_, st), do: {:noreply, st}

  defp attempt(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, why -> {:error, {kind, why}}
  end
end
