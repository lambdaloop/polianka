defmodule Polianka.Upgrade.TopicServerAppendsTest do
  @moduledoc """
  Topic.Server vsn 5 -> 6: hub appends run in a task and the server keeps the callers that wait (`appends`).
  A state struct of vsn 5 has no such key: code_change must rebuild it, or the first append after a hot
  load raises a KeyError in the server.
  """
  use ExUnit.Case, async: true

  alias Polianka.Topic.Server, as: TS

  test "a vsn 5 struct (no appends key) gets an empty one and keeps the rest" do
    v5 = %TS.State{
      topic: "t_up_ap",
      store: :s,
      store_name: :n,
      proj_mod: Polianka.Projection,
      ingest: nil,
      seq: 9,
      vsn: 5
    }

    old = v5 |> Map.from_struct() |> Map.delete(:appends) |> Map.put(:__struct__, TS.State)
    refute Map.has_key?(old, :appends)

    {:ok, new} = TS.code_change(5, old, [])
    assert %TS.State{vsn: 6, topic: "t_up_ap", seq: 9, appends: %{}} = new
    assert {:ok, ^new} = TS.code_change(6, new, [])
  end

  test "a vsn 5 plain map is rebuilt too" do
    {:ok, new} = TS.code_change(5, %{vsn: 5, topic: "t_up_ap2", seq: 3, store: :s, store_name: :n}, [])
    assert %TS.State{vsn: 6, seq: 3, appends: %{}} = new
  end
end
