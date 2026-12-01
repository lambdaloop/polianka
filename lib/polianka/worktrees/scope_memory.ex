defmodule Polianka.Worktrees.ScopeMemory do
  @moduledoc """
  The last good sandbox scope a land read for each session (`Polianka.Worktrees.LandCheck`). A read that times out
  while the session's runtime is busy (host load) reuses it for up to 10 min, the rule the watches use
  (`Polianka.Watches.Watch`). Only a good read is stored: an error is never reused.

  A child of `Polianka.Worktrees`: this process owns the table, so it lives as long as the hub does.
  """
  use GenServer

  @table :polianka_worktree_scope_memory
  @reuse_ms 10 * 60 * 1000

  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def code_change(_old, st, _extra), do: {:ok, st}

  @doc "Remember `scope` as the last good read of session `sid`. Nothing is kept when the process cannot start."
  def put(sid, scope), do: put(sid, scope, now())

  @doc false
  def put(sid, scope, at) do
    ensure_started()
    if :ets.whereis(@table) != :undefined, do: :ets.insert(@table, {sid, scope, at})
    :ok
  end

  # a hot reload adds this child to a supervisor that is already running: start it on first use, as Snapshot does
  defp ensure_started do
    if :ets.whereis(@table) == :undefined do
      try do
        Supervisor.start_child(Polianka.Worktrees, __MODULE__)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @doc """
  `{:ok, scope}` for the last good read of `sid` when it is at most 10 min old; `{:old, age_ms}` when it is older;
  `:none` when there is no good read to reuse.
  """
  def recent(sid) do
    case :ets.whereis(@table) != :undefined && :ets.lookup(@table, sid) do
      [{^sid, scope, at}] ->
        age = now() - at
        if age <= @reuse_ms, do: {:ok, scope}, else: {:old, age}

      _ ->
        :none
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
