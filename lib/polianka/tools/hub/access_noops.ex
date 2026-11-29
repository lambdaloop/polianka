defmodule Polianka.Tools.Hub.AccessNoops do
  @moduledoc false
  # Remembers which "request for access already granted" cases were reported, so a repeat is
  # recognized. Read-only `seen?/1`: the marker is written after the delivery (`mark/1`), so a build
  # re-run after an io park sees the same first-time decision instead of its own marker.

  @table :polianka_access_noops

  def seen?(key) do
    ensure_table()
    :ets.lookup(@table, key) != []
  end

  def mark(key) do
    ensure_table()
    :ets.insert(@table, {key, true})
  end

  defp ensure_table do
    if :ets.whereis(@table) == :undefined do
      try do
        :ets.new(@table, [:named_table, :public, :set])
      rescue
        ArgumentError -> :ok
      end
    end
  end
end
