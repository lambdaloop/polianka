defmodule Polianka.Root.ObligationEventsTest do
  use ExUnit.Case, async: true
  alias Polianka.Root.{Obligations, Server}

  defp ev(type, node, p) do
    {:ok, e} =
      Polianka.Boundary.Event.parse(%{"type" => type, "node" => node, "payload" => Map.put_new(p, "node", node)})

    e
  end

  test "messages to the manager are owed until it answers; waiting_on and ended sessions are tracked" do
    o = Obligations.new()

    o =
      Server.obl_from_events(
        o,
        "root",
        [ev("input.received", "root", %{"from" => "w1", "text" => "need a decision", "reason" => "message"})],
        1_000
      )

    assert [%{"from" => "w1"}] = o["msgs"]
    # a done report owes nothing
    o2 =
      Server.obl_from_events(
        o,
        "root",
        [ev("input.received", "root", %{"from" => "w2", "text" => "done", "reason" => "done"})],
        1_000
      )

    assert length(o2["msgs"]) == 1

    o =
      Server.obl_from_events(o, "root", [ev("input.received", "w1", %{"from" => "root", "text" => "go ahead"})], 2_000)

    assert o["msgs"] == []

    o =
      Server.obl_from_events(
        o,
        "root",
        [ev("session.status", "root", %{"waiting_on" => ["w1", %{"id" => "w2"}]})],
        3_000
      )

    assert Enum.sort(Obligations.waiting_on(o, "root")) == ["w1", "w2"]
    o = Server.obl_from_events(o, "root", [ev("session.completed", "w1", %{})], 4_000)
    refute "w1" in Obligations.waiting_on(o, "root")
    # unrelated events change nothing
    assert Server.obl_from_events(o, "root", [ev("post.created", "w2", %{})], 5_000) == o
  end

  test "R8: committed ledger.appended events feed the manager ledger card lines" do
    evs = [
      ev("ledger.appended", "w1", %{
        "kind" => "entry",
        "entry" => %{"id" => "L1", "type" => "decision", "text" => "use pg"}
      }),
      ev("input.received", "root", %{"from" => "w1", "text" => "x"}),
      ev("ledger.appended", "w1", %{"kind" => "status", "status" => %{"target" => "L1", "op" => "pin"}})
    ]

    lines = Server.ledger_from_events([], evs)
    assert [%{"kind" => "entry", "id" => "L1"}, %{"kind" => "status", "target" => "L1", "op" => "pin"}] = lines
    f = Polianka.Root.Ledger.fold_lines(lines)
    assert f.entries["L1"]["pinned"] == true
    assert Server.ledger_from_events(lines, []) == lines
  end

  test "a child waiting on the manager stops waiting once the manager messages it" do
    o =
      Server.obl_from_events(
        %{},
        "root",
        [
          ev("session.status", "w1", %{"waiting_on" => ["root"]}),
          ev("session.status", "w2", %{"waiting_on" => ["root"]})
        ],
        1_000
      )

    assert Obligations.waiting_on(o, "w1") == ["root"]

    o =
      Server.obl_from_events(o, "root", [ev("input.received", "w1", %{"from" => "root", "text" => "go ahead"})], 2_000)

    assert Obligations.waiting_on(o, "w1") == []
    assert Obligations.waiting_on(o, "w2") == ["root"]
  end
end
