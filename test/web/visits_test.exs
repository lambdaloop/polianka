defmodule PoliankaWeb.VisitsTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.Visits

  test "pings on one session within the gap extend one visit" do
    {v1, true} = Visits.step(nil, "a", true, 1000)
    assert v1 == [1000, 30, "a"]
    {v2, false} = Visits.step(v1, "a", true, 1030)
    assert v2 == [1000, 60, "a"]
    {v3, false} = Visits.step(v2, "a", true, 1060)
    assert v3 == [1000, 90, "a"]
  end

  test "a return to the same session within 60 s merges, a later one starts a visit" do
    last = [1000, 30, "a"]
    assert {[1000, _, "a"], false} = Visits.step(last, "a", true, 1085)
    assert {[1200, 30, "a"], true} = Visits.step(last, "a", true, 1200)
  end

  test "another session starts a new visit" do
    assert {[1010, 30, "b"], true} = Visits.step([1000, 30, "a"], "b", true, 1010)
  end

  test "hidden closes the visit at that moment; a stray hidden changes nothing" do
    assert {[1000, 12, "a"], false} = Visits.step([1000, 30, "a"], "a", false, 1012)
    assert {nil, false} = Visits.step([1000, 30, "a"], "b", false, 1012)
    assert {nil, false} = Visits.step(nil, "a", false, 5)
  end

  test "record keeps visits per day, totals and last visit, and never drops old days" do
    id = "vt#{System.unique_integer([:positive])}"
    t = System.os_time(:second) - 40 * 86_400
    Visits.record(id, true, t)
    Visits.record(id, true, t + 30)
    Visits.record(id, false, t + 50)
    Visits.record("other", true, t + 100)
    mine = Enum.filter(Visits.all(from: t - 1, to: t + 200), fn [_, _, n] -> n == id end)
    assert mine == [[t, 50, id]]
    assert Visits.totals(mine)[id] == 50
    assert Visits.last_visits(mine)[id] == t + 50
    assert Visits.day_of(t) in Visits.day_keys()
  end
end
