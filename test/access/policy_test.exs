defmodule Polianka.Access.PolicyTest do
  use ExUnit.Case, async: true
  alias Polianka.Access.Policy

  test "rank orders levels and defaults unknown to the given rank" do
    assert [0, 1, 2] == Enum.map(Policy.levels(), &Policy.rank/1)
    assert Policy.rank(nil) == 0
    assert Policy.rank("bogus", 2) == 2
  end

  test "wider picks the broader network and tolerates nil" do
    assert Policy.wider(nil, "off") == "off"
    assert Policy.wider("on", nil) == "on"
    assert Policy.wider("hub-only", "on") == "on"
    assert Policy.wider("on", "off") == "on"
    assert Policy.wider?("on", "hub-only")
    refute Policy.wider?("off", "off")
  end
end
