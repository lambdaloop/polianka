defmodule Polianka.Broker.ResultReviewTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker.ResultReview
  alias Polianka.Projection

  @now "2026-11-22T10:00:00Z"

  # a topic with one key result r1 (and its ledger result entry), built through the real projection
  defp proj(extra \\ []) do
    result = %{
      "id" => "r1",
      "node" => "s1",
      "topic" => "t1",
      "claim" => "X is 3",
      "key" => true,
      "status" => "accepted",
      "reviews" => [],
      "metrics" => %{},
      "created_at" => @now,
      "updated_at" => @now
    }

    le = %{
      "id" => "L1",
      "type" => "result",
      "text" => "X is 3",
      "status" => "active",
      "ts" => @now,
      "topic" => "t1",
      "by" => %{"kind" => "agent", "node" => "s1"},
      "links" => [%{"kind" => "result", "ref" => "r1"}],
      "tags" => [],
      "fields" => %{"result" => "r1", "review_status" => "accepted"}
    }

    evs =
      [
        %{
          "type" => "ledger.appended",
          "topic" => "t1",
          "node" => "s1",
          "payload" => %{"kind" => "entry", "entry" => le}
        },
        %{
          "type" => "result.created",
          "topic" => "t1",
          "node" => "s1",
          "payload" => %{"result" => result, "post" => %{"id" => "p1"}}
        }
      ] ++ extra

    Enum.reduce(evs, Projection.new(), &Projection.apply(&2, &1))
  end

  defp run(st, args, actor \\ "human") do
    ResultReview.review(
      %{"op" => "review_result", "actor" => actor, "via" => "web", "args" => args},
      &Projection.rows(st, &1),
      @now
    )
  end

  defp fold(st, evs),
    do:
      Enum.reduce(evs, st, fn e, s ->
        Projection.apply(s, %{"type" => e.type, "topic" => "t1", "node" => e.node, "payload" => e.payload, "ts" => @now})
      end)

  defp row(st, t, id), do: Enum.find(Projection.rows(st, t), &(&1["id"] == id))

  test "accept pins a ledger fact, records result.reviewed and tells the owner" do
    st = proj()
    {:ok, evs, info} = run(st, %{"result" => "r1", "status" => "accepted", "note" => "checked"})
    assert info.owner == "s1" and info.status == "accepted" and is_binary(info.fact)
    assert info.deliver =~ "[re: result r1 v1] [polianka] Lili accepted your result r1"
    assert info.deliver =~ "It is now ledger fact #{info.fact}"
    st = fold(st, evs)
    assert row(st, "results", "r1")["accepted_fact"] == info.fact
    assert row(st, "ledger_entries", info.fact)["pinned"] in [true, 1]
    assert [%{"verdict" => "accept"} | _] = Enum.reverse(row(st, "results", "r1")["reviews"])

    # re-accepting keeps the same fact
    {:ok, evs2, info2} = run(st, %{"result" => "r1", "status" => "accepted", "note" => "again"})
    assert info2.fact == info.fact
    refute Enum.any?(evs2, &(&1.payload["kind"] == "entry"))
  end

  test "reject reverts the accepted fact and sends the reason with the rule hint" do
    st = proj()
    {:ok, evs, %{fact: f}} = run(st, %{"result" => "r1", "status" => "accepted"})
    st = fold(st, evs)
    {:ok, evs, info} = run(st, %{"result" => "r1", "status" => "rejected", "note" => "wrong units"})
    assert info.status == "rejected" and info.fact == nil
    assert info.deliver =~ ~s|reason: "wrong units"|
    assert info.deliver =~ "Do not build on it"
    assert info.deliver =~ "hub_rule"
    st = fold(st, evs)
    assert row(st, "ledger_entries", f)["status"] == "reverted"
    assert row(st, "results", "r1")["status"] == "rejected"
  end

  test "flipping a rejected result back needs a note; unreview restores it quietly" do
    st = proj()
    {:ok, evs, _} = run(st, %{"result" => "r1", "status" => "rejected"})
    st = fold(st, evs)
    assert {:error, {:invalid_args, "note required" <> _}} = run(st, %{"result" => "r1", "status" => "accepted"})
    {:ok, _evs, info} = run(st, %{"result" => "r1", "status" => "unreview"})
    assert info.status == "accepted" and info.deliver == nil
  end

  test "refusals: agents, unknown results, bad status" do
    st = proj()
    assert {:error, :human_only} = run(st, %{"result" => "r1", "status" => "accepted"}, "agent")
    assert {:error, {:invalid_args, "unknown_result"}} = run(st, %{"result" => "nope", "status" => "accepted"})
    assert {:error, {:invalid_args, _}} = run(st, %{"result" => "r1", "status" => "maybe"})
  end
end
