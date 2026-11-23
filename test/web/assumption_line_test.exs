defmodule PoliankaWeb.AssumptionLineTest do
  use ExUnit.Case, async: true
    alias PoliankaWeb.Controls.SessionCards

  test "an assumption made while Lili was away is one muted line with Undo, never a card" do
    a = %{"id" => "L1", "type" => "assumption", "text" => "Opus — which model?",
      "fields" => %{"chosen" => "opus", "options" => [%{"id" => "opus", "label" => "Opus"}, %{"id" => "sonnet", "label" => "Sonnet"}]}}

    h =
      SessionCards.render(%{assumptions: [a], intents: [], done: MapSet.new(), msg: nil, other: nil, myself: nil, __changed__: nil})
      |> Phoenix.HTML.Safe.to_iodata()
      |> IO.iodata_to_binary()

    refute h =~ "Decided while you were away"
    refute h =~ ~s(class="card)
    assert h =~ "assumed: Opus — which model?"
    assert h =~ "Sonnet"
    refute h =~ ~s(phx-value-option="opus")
  end
end
