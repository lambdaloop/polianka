defmodule Polianka.BuildSlots.TestCache do
  @moduledoc """
  Test results cached by (commit, command, toolchain) (§7.2). Only meaningful for a clean
  tree: callers check `Polianka.Worktrees.Dirty.tracked_dirty?/1` before `put/4`. Persisted
  in a dets file under `cache_dir`; reads go straight to the table.
  """
  use GenServer

  # vsn 1: the state is a struct (before this module had no @vsn and a plain `%{}`)
  @vsn 1

  defmodule State do
    @moduledoc false
    defstruct table: :polianka_test_cache
  end

  @table :polianka_test_cache

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def get(commit, command, toolchain) do
    case :dets.lookup(@table, {commit, command, toolchain}) do
      [{_, v}] -> {:ok, v}
      _ -> :miss
    end
  catch
    _, _ -> :miss
  end

  @doc "Store a result map (e.g. `%{exit: 0, summary: ...}`)."
  def put(commit, command, toolchain, result) when is_binary(commit) and is_map(result) do
    :dets.insert(@table, {{commit, command, toolchain}, Map.put(result, :at, DateTime.utc_now())})
  end

  def delete(commit, command, toolchain), do: :dets.delete(@table, {commit, command, toolchain})

  @impl true
  def init(opts) do
    path = opts[:path]
    File.mkdir_p!(Path.dirname(path))
    {:ok, _} = :dets.open_file(@table, file: String.to_charlist(path), type: :set, auto_save: 5_000)
    Process.flag(:trap_exit, true)
    {:ok, %State{}}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, if(is_struct(st, State), do: st, else: struct(State, st))}

  @impl true
  def terminate(_, _), do: :dets.close(@table)
end
