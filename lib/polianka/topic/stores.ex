defmodule Polianka.Topic.Stores do
  @moduledoc """
  Owns the per-topic file stores (`Polianka.Topic.Store.open_file/3`): one `EventStore` per topic.db,
  registered under `via/1`. Idle until a topic node opens a file.
  """
  alias Polianka.EventStore

  @sup Polianka.Topic.Stores
  @registry Polianka.Topic.StoreRegistry

  @doc "Supervision tree entries (a registry and a dynamic supervisor)."
  def child_specs do
    [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, name: @sup, strategy: :one_for_one}
    ]
  end

  def via(topic), do: {:via, Registry, {@registry, topic}}

  @doc "Start an EventStore child; `{:error, :stores_not_started}` when the supervisor is not running."
  def start(opts) do
    if Process.whereis(@sup) do
      spec = %{EventStore.child_spec(opts) | restart: :temporary}

      case DynamicSupervisor.start_child(@sup, spec) do
        {:ok, pid} -> wait(pid, opts)
        {:error, {:already_started, pid}} -> {:ok, pid}
        other -> other
      end
    else
      {:error, :stores_not_started}
    end
  end

  defp wait(pid, opts) do
    case EventStore.await_ready(pid, Keyword.get(opts, :lock_wait, 120_000) + 10_000) do
      :ok -> {:ok, pid}
      {:error, _} = e -> e
    end
  end

  def stop(topic) do
    case Registry.lookup(@registry, topic) do
      [{pid, _}] -> DynamicSupervisor.terminate_child(@sup, pid)
      [] -> :ok
    end
  end
end
