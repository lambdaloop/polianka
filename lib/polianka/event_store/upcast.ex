defmodule Polianka.EventStore.Upcast do
  @moduledoc """
  Event-level upcast: brings a stored event of any version to the current shape.

  Stored events carry their schema version in `"v"` (the `v` column of core.db; new events are
  written with `Polianka.Protocol.Upcast.current_version/0`). An event without `"v"` (nil, 0 or
  missing: a TS-stack row or a hand-built fixture) is treated as version 1. Payloads are walked
  through the `Polianka.Protocol.Upcast` chain, and the returned event always names the current
  version. An event from a newer build keeps its own `"v"` and gets `"newer_version" => true`.
  """
  alias Polianka.Protocol.Upcast

  @spec upcast(map) :: map
  def upcast(%{"type" => type} = ev) when is_binary(type) do
    cur = Upcast.current_version()
    v = ev["v"]

    cond do
      is_integer(v) and v > cur ->
        Map.put(ev, "newer_version", true)

      true ->
        payload = Upcast.upcast(type, ev["payload"] || %{}, v)
        ev |> Map.put("payload", payload) |> Map.put("v", cur)
    end
  end

  def upcast(other), do: other
end
