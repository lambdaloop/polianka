defmodule Polianka.EventStore.Migrate do
  @moduledoc false
  # Hot-reload migration of the `Polianka.EventStore` process state (see `code_change/3` there).
  # vsn 2: plain map -> `State` struct. vsn 4: the flat backup_*, disk_* and segment_* keys moved into
  # the nested `backups`, `disk` and `seg` maps.

  alias Polianka.EventStore
  alias Polianka.EventStore.State

  @doc "Any older state (plain map or `State` struct) -> the current `State`."
  def state(%State{vsn: v} = st) when v >= 4, do: st

  def state(st) do
    old = if is_struct(st), do: Map.from_struct(st), else: st
    nested = %{vsn: EventStore.vsn(), backups: backups(old), disk: disk(old), seg: seg(old)}
    struct(State, old |> Map.drop([:backups, :disk, :seg]) |> Map.merge(nested))
  end

  defp backups(old) do
    %{
      dir: old[:backups_dir],
      hour: old[:backup_hour],
      hours: old[:backup_hours],
      day: old[:backup_day],
      retry: old[:backup_retry] || 0
    }
  end

  defp disk(old) do
    %{
      mode: old[:disk] || :ok,
      ms: Map.get(old, :disk_ms, 60_000),
      df: old[:df],
      free_pct: old[:free_pct],
      task: old[:disk_task]
    }
  end

  defp seg(old) do
    Map.merge(%{last: 0, task: nil, waiters: []}, old[:seg] || %{})
    |> Map.merge(%{dir: old[:segments_dir], ms: Map.get(old, :segment_ms, 60_000)})
  end
end
