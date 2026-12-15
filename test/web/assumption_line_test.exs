defmodule PoliankaWeb.AssumptionLineTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.Controls.SessionCards

  defp html(a, pop, review \\ false) do
    SessionCards.render(%{
      review: review,
      assumptions: [a],
      intents: [],
      done: MapSet.new(),
      msg: nil,
      other: nil,
      pop: pop,
      myself: nil,
      __changed__: nil
    })
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  @a %{
    "id" => "L1",
    "type" => "assumption",
    "text" => "Opus — which model?",
    "fields" => %{
      "chosen" => "opus",
      "question" => "which model?",
      "body" => "cost matters",
      "allow_free_text" => true,
      "options" => [
        %{"id" => "opus", "label" => "Opus", "consequence" => "slower"},
        %{"id" => "sonnet", "label" => "Sonnet"}
      ]
    }
  }

  test "assumptions made while Lili was away are one bar: count, Review, All fine ✓; never a card" do
    h = html(@a, nil)
    refute h =~ ~s(class="card)
    assert h =~ ~s(id="sx-bar") and h =~ "1 answer I assumed<span class=\"sx-away\"> while you were away"
    assert h =~ ~s(phx-click="review") and h =~ "Review"
    assert h =~ ~s(phx-click="all_fine") and h =~ "All fine ✓"
    refute h =~ ~s(id="sx-rows")
    refute h =~ "<dialog"
  end

  test "Review opens one row per assumption: the assumed chip keeps it, another option switches, ✓ keeps" do
    h = html(@a, nil, true)
    [_, rows] = String.split(h, ~s(id="sx-rows"), parts: 2)
    assert rows =~ "which model?" and rows =~ ~s(phx-click="pop")
    assert rows =~ ~r/class="sx-chip on"[^>]*phx-click="keep"[^>]*phx-value-option="opus"/
    assert rows =~ ~r/class="sx-chip ?"[^>]*phx-click="override"[^>]*phx-value-option="sonnet"/
    assert rows =~ "Something else…"
    assert rows =~ ~r/class="btn ghost tiny sx-ok"[^>]*phx-click="keep"/
    assert html(Map.put(@a, "from", "child"), nil, true) =~ "from child"
  end

  test "tapping the line pops up the question: body, every option with consequence, the assumed one marked" do
    h = html(@a, "L1")
    [_, dlg] = String.split(h, "<dialog", parts: 2)
    assert dlg =~ "which model?"
    assert dlg =~ "cost matters"
    assert dlg =~ "slower"
    # the assumed option keeps it, another option overrides it
    assert dlg =~ ~r/phx-click="keep"[^>]*phx-value-option="opus"/
    assert dlg =~ ~r/phx-click="override"[^>]*phx-value-option="sonnet"/
    assert dlg =~ "Assumed</span>"
    assert dlg =~ ~s(name="text")
    # no free text unless the ask allowed it; older entries keep their question from the text
    old = %{@a | "fields" => Map.drop(@a["fields"], ["question", "allow_free_text"])}
    h2 = html(old, "L1")
    refute h2 =~ ~s(name="text")
    assert h2 =~ ~s(<h2 id="sx-pop-h">which model?</h2>)
  end

  test "an assumption shows only in its session and that session's manager, named in the manager" do
    sess = %{
      "c" => %{"id" => "c", "name" => "child", "parent" => "b"},
      "b" => %{"id" => "b", "name" => "builder", "parent" => nil}
    }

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
    ev = fn rowid, type, p ->
      %{"rowid" => rowid, "type" => type, "takeaway" => "t#{rowid}", "payload" => p, "node" => "n"}
    end

    made = &ev.(&1, "assumption.made", %{"ledger_id" => &2, "session" => "n"})

    events = [
      made.(1, "L1"),
      made.(2, "L2"),
      made.(3, "L3"),
      ev.(4, "ledger.appended", %{"kind" => "status", "status" => %{"target" => "L1", "op" => "confirm"}}),
      ev.(5, "ledger.appended", %{
        "kind" => "entry",
        "entry" => %{"id" => "L9", "type" => "agreement", "supersedes" => "L2"}
      })
    ]

    d = PoliankaWeb.Read.PagesC.build(events, %{}, nil)
    texts = Enum.map(d.behavior, & &1["text"])
    assert "t3" in texts
    refute "t1" in texts
    refute "t2" in texts
    assert "t5" in texts
  end
end
