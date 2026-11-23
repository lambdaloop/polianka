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
    # the correction sits inside the expansion; ✓ is outside it, one tap
    [inside, outside] = String.split(h, "</details>", parts: 2)
    assert inside =~ ~s(phx-click="override")
    assert outside =~ ~s(phx-click="keep")
    refute h =~ ~s(phx-value-option="opus")
    # one tap ✓: keep the assumed option as Lili's answer
    assert h =~ ~s(phx-click="keep")
    assert h =~ "✓"
  end

  test "an assumption shows only in its session and that session's manager, named in the manager" do
    sess = %{"c" => %{"id" => "c", "name" => "child", "parent" => "b"}, "b" => %{"id" => "b", "name" => "builder", "parent" => nil}}
    a = %{"by_node" => "c"}
    assert SessionCards.assumption_here?(a, "c", false, sess)
    assert SessionCards.assumption_here?(a, "b", false, sess)
    refute SessionCards.assumption_here?(a, "m", true, sess)
    refute SessionCards.assumption_here?(a, "x", false, sess)
    top = %{"by_node" => "b"}
    assert SessionCards.assumption_here?(top, "m", true, sess)
    refute SessionCards.assumption_here?(top, "x", false, sess)
    refute SessionCards.assumption_here?(%{"by_node" => nil}, "x", false, sess)
    assert SessionCards.assumption_here?(%{"by_node" => nil}, "m", true, sess)
  end

  test "Needs you offers ✓ Fine on an assumption item, not on other notes" do
    it = %{"source_type" => "ledger", "subkind" => "ledger:assumption", "source_id" => "L1"}
    assert PoliankaWeb.InboxLive.assumption?(it)
    assert PoliankaWeb.InboxLive.kind(it) == "Assumed"
    refute PoliankaWeb.InboxLive.assumption?(%{it | "subkind" => "ledger:fact"})
  end

  test "an assumption kept (✓) or overridden leaves the feed; others stay" do
    ev = fn rowid, type, p -> %{"rowid" => rowid, "type" => type, "takeaway" => "t#{rowid}", "payload" => p, "node" => "n"} end
    made = &ev.(&1, "assumption.made", %{"ledger_id" => &2, "session" => "n"})
    events = [made.(1, "L1"), made.(2, "L2"), made.(3, "L3"),
      ev.(4, "ledger.appended", %{"kind" => "status", "status" => %{"target" => "L1", "op" => "confirm"}}),
      ev.(5, "ledger.appended", %{"kind" => "entry", "entry" => %{"id" => "L9", "type" => "agreement", "supersedes" => "L2"}})]
    d = PoliankaWeb.Read.PagesC.build(events, %{}, nil)
    texts = Enum.map(d.behavior, & &1["text"])
    assert "t3" in texts
    refute "t1" in texts
    refute "t2" in texts
    assert "t5" in texts
  end
end
