defmodule Polianka.Edge.ReplayEffortTest do
  # what a reattached jcode is sent (Models.replay_level): the stored level, never a level guessed for a model jcode
  # has not reported. Before the fix, a stored off was sent as xhigh while the model was unknown and as none once it
  # was known, so jcode (and its transcript) flipped between none and xhigh on every reattach.
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.Models
  alias Polianka.Jcode.Effort

  @sonnet "claude/claude-sonnet-5-5"
  @opus "anthropic/claude-opus-5-5"

  test "a stored off on an unknown model is skipped, never sent as a guessed xhigh" do
    for model <- [nil, "", "unknown"] do
      assert Models.replay_level("off", model, false) == :skip
      assert Models.replay_level("off", model, true) == :skip
    end
  end

  test "a stored off on a known model is sent unchanged as none" do
    assert Models.replay_level("off", @sonnet, false) == {"off", nil}
    assert Effort.wire("off") == "none"
  end

  test "a real stored level is sent without a model" do
    assert Models.replay_level("high", nil, false) == {"high", nil}
    assert Models.replay_level("xhigh", "unknown", false) == {"xhigh", nil}
  end

  test "a replacement needs a known model and is reported with its reason" do
    assert Models.replay_level("off", @opus, false) == {"medium", :off_always_on}
    assert Models.replay_level("off", @sonnet, true) == {"high", :off_once}
    assert Models.replay_level("swarm", @sonnet, false) == {"high", :invalid}
  end

  test "reattaches while the model is known and unknown in turn send one level, the stored one" do
    bursts = [nil, @sonnet, "unknown", @sonnet, nil, @sonnet]
    sent = Enum.map(bursts, &Models.replay_level("off", &1, false))

    assert Enum.count(sent, &(&1 == :skip)) == 3

    wires = for {level, _reason} <- sent, do: Effort.wire(level)
    assert wires == ["none", "none", "none"]
  end
end
