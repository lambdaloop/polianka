defmodule PoliankaWeb.HeaderCostTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.SessionLive.Header

  test "B170: a stale rollup lower than the session's own cost never lowers the chip" do
    assert Header.shown_cost(1.0, 2.0) == 2.0
    assert Header.shown_cost(3.0, 2.0) == 3.0
    assert Header.shown_cost(nil, 2.0) == 2.0
    assert Header.shown_cost(1.5, nil) == 1.5
    assert Header.shown_cost(nil, nil) == nil
  end
end
