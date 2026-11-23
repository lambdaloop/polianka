defmodule Polianka.Health.SignalsTest do
  # TS hub health.py:52-79 topic warnings
  use ExUnit.Case, async: false
  alias Polianka.Health.Signals

  setup do
    Signals.reset()
    :ok
  end

  test "supersede fights, clock skew and triage floods warn" do
    t = 1_700_000_000
    for i <- 1..4, do: Signals.note_supersede("tp_h", t + i)
    Signals.note_event("tp_h", DateTime.to_iso8601(DateTime.from_unix!(t - 600)), "x", t)
    for i <- 1..121, do: Signals.note_event("tp_h", nil, "inbox.triage", t + i)
    w = Signals.topic_warnings("tp_h", t + 200)
    assert Enum.any?(w, &(&1 =~ "fighting over this topic"))
    assert Enum.any?(w, &(&1 =~ "10 min behind"))
    assert Enum.any?(w, &(&1 =~ "re-ranked the inbox 121 times"))
    assert Enum.any?(Signals.all_warnings(), &(&1.topic == "tp_h"))
  end

  test "old or few signals do not warn" do
    t = 1_700_000_000
    for i <- 1..4, do: Signals.note_supersede("tp_q", t + i)
    Signals.note_event("tp_q", DateTime.to_iso8601(DateTime.from_unix!(t)), "x", t + 30)
    assert Signals.topic_warnings("tp_q", t + 1000) == []
  end
end
