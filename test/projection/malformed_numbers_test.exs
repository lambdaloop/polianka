defmodule Polianka.Projection.MalformedNumbersTest do
  use ExUnit.Case, async: true

  alias Polianka.Projection.{Costs, Reports}

  test "B201: to_i reads numbers and falls back to zero for anything else" do
    assert Reports.to_i(" 12 ") == 12
    assert Reports.to_i("12abc") == 12
    assert Reports.to_i("abc") == 0
    assert Reports.to_i(%{}) == 0
    assert Reports.to_i([1]) == 0
  end

  test "B201: a non-numeric cost_usd leaves the state alone instead of raising" do
    st = %{}

    ev = %{
      "node" => "n1",
      "topic" => "t",
      "received_at" => "2026-01-01T00:00:00Z",
      "payload" => %{"cost_usd" => "lots"}
    }

    assert Costs.cost_on_status(st, ev, nil) == st
  end
end
