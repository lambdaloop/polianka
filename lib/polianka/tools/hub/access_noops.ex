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

  # Owned by a supervised Agent under Polianka.Aux (fixed child id: racing first callers cannot make two owners):
  # a table created inside the tool call's own short-lived process died with it, so a repeat was never recognized.
  defp ensure_table do
    if :ets.whereis(@table) == :undefined do
      spec = %{
        id: __MODULE__.TableOwner,
        start: {Agent, :start_link, [fn -> :ets.new(@table, [:named_table, :public, :set]) end]}
      }

      Supervisor.start_child(Polianka.Aux, spec)
    end

    :ok
  end
end
