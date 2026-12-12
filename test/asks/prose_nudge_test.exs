defmodule Polianka.Asks.ProseNudgeTest do
  use ExUnit.Case, async: true
  alias Polianka.Asks.ProseNudge

  @held "The figure is drafted; the inclusion stays held until Lili answers the resolution and inclusion question."

  test "a turn ending on a question for Lili in prose, with no card open, gets the hub_ask nudge" do
    assert ProseNudge.text(@held, [], "s1") =~ "File it with hub_ask"
    assert ProseNudge.text("Waiting for your decision on the loss.", [], "s1") =~ "hub_ask"
    assert ProseNudge.text(@held, [%{"session" => "s2", "status" => "open"}], "s1") =~ "hub_ask"
    assert ProseNudge.text(@held, [%{"session" => "s1", "status" => "answered"}], "s1") =~ "hub_ask"
  end

  test "no nudge when the session has an open card, for ordinary text, or for junk" do
    assert ProseNudge.text(@held, [%{"session" => "s1", "status" => "open"}], "s1") == nil
    assert ProseNudge.text("Gate is green; landed the fix and told the manager.", [], "s1") == nil
    assert ProseNudge.text(nil, [], "s1") == nil
    assert ProseNudge.text(@held, :bad, nil) == nil
    assert ProseNudge.text(@held, :bad, "s1") =~ "hub_ask"
  end
end
