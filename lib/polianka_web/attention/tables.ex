defmodule PoliankaWeb.Attention.Tables do
  @moduledoc """
  Named ETS tables for the attention pages. A table is owned by a long-lived task under `Polianka.Tasks`, so
  it survives the request that created it and hot reloads.
  """

  @doc "Make sure the public named table `name` exists; returns `name`."
  def ensure(name) when is_atom(name) do
    if :ets.whereis(name) == :undefined, do: create(name)
    name
  end

  defp create(name) do
    me = self()
    ref = make_ref()

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      try do
        :ets.new(name, [:named_table, :public, :set, read_concurrency: true])
        send(me, {ref, :ok})

        receive do
          :stop -> :ok
        end
      rescue
        ArgumentError -> send(me, {ref, :ok})
      end
    end)

    receive do
      {^ref, :ok} -> :ok
    after
      1_000 -> :ok
    end
  end
end
