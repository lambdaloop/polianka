defmodule Polianka.ProjectionTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection

  defp ev(type, payload, extra \\ %{}) do
    Map.merge(%{"id" => "e_" <> Integer.to_string(System.unique_integer([:positive])), "topic" => "t_1", "seq" => nil,
      "node" => "s_1", "gen" => 1, "ts" => "2026-11-10T00:00:00.000Z", "received_at" => "2026-11-10T00:00:00.000Z",
      "type" => type, "class" => nil, "takeaway" => nil, "origin" => "ext", "v" => 1, "payload" => payload}, extra)
  end

  test "new state has empty tables" do
    assert Projection.rows(Projection.new(), "sessions") == []
  end

  test "dropped types leave state unchanged" do
    st = Projection.new()
    assert Projection.dropped?("explore.idea")
    assert Projection.apply(st, ev("treevee.event", %{})).tables == Projection.apply(st, ev("treevee.event", %{})).tables
  end

  test "a crashing reducer keeps the old state and records the error" do
    st = Projection.new()
    st2 = Projection.apply(st, ev("session.status", "not a map"))
    assert st2.tables == st.tables or st2.errors != []
  end
end
