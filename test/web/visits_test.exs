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

  test "days kept while the store was unreadable merge with the stored day and never replace it" do
    assert [[1, 5, "a"], [2, 5, "b"], [9, 1, "c"]] =
             PoliankaWeb.Visits.merge_partial([[1, 5, "a"], [9, 1, "c"]], [[2, 5, "b"], [1, 5, "a"]])

    assert [[1, 5, "a"]] = PoliankaWeb.Visits.merge_partial([[1, 5, "a"]], [])
  end

  describe "journal back-fill" do
    alias PoliankaWeb.Visits.Backfill

    defp line(ts, nid, vis),
      do: "#{ts} host polianka[1]:   Parameters: %{\"nid\" => \"#{nid}\", \"view\" => \"chat\", \"visible\" => #{vis}}"

    test "parse reads ping lines and skips the rest" do
      lines = [line("2020-03-04T10:00:00+00:00", "s_a", true), "noise", line("2020-03-04T10:00:30+00:00", "s_a", false)]
      assert [{t, "s_a", true}, {_, "s_a", false}] = Backfill.parse(lines)
      assert t == 1_583_316_000
    end

    test "pings fold into the same visits as live recording and respect the cut-off" do
      pings = [{1000, "a", true}, {1030, "a", true}, {1045, "a", false}, {1200, "b", true}, {5000, "a", true}]
      assert Backfill.visits(pings, 4000) == [[1000, 45, "a"], [1200, 30, "b"]]
    end

    test "run stores visits for old days and a second run does not double them" do
      lines = [line("2020-03-04T10:00:00+00:00", "bf_a", true), line("2020-03-04T10:00:30+00:00", "bf_a", false)]
      before = 1_583_400_000
      assert {:ok, %{visits: 1, days: 1}} = Backfill.run(lines: lines, before: before, touches: [])
      assert {:ok, %{visits: 1}} = Backfill.run(lines: lines, before: before, touches: [])
      mine = Enum.filter(Visits.all(from: 1_583_300_000, to: 1_583_400_000), fn [_, _, n] -> n == "bf_a" end)
      assert mine == [[1_583_316_000, 30, "bf_a"]]
    end
  end
end
