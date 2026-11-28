defmodule Polianka.Review.ReviewerTest do
  use ExUnit.Case, async: true
  alias Polianka.Review.Reviewer

  @r %{"id" => "R0001abcd", "claim" => "Loss drops 20% on val!", "key" => "k", "node" => "s1", "status" => "proposed"}
  @rec %{"id" => "rv1", "name" => "review-loss-drops-20-abcd", "model" => "openai/gpt", "thinking" => "high"}

  test "picks another vendor and plans the spawn" do
    assert %{model: "openai/gpt", same_vendor: false} =
             Reviewer.pick_model("anthropic/claude", nil, ["anthropic/x", "openai/gpt"])

    assert %{model: "anthropic/x", same_vendor: true} = Reviewer.pick_model("anthropic/claude", nil, ["anthropic/x"])

    assert {:ok, %{spawn: s}} =
             Reviewer.request(@r, producer_model: "anthropic/claude", cands: ["openai/gpt"], focus: "val split")

    assert s["name"] == "review-loss-drops-20-abcd" and s["role"] == "reviewer" and s["model"] == "openai/gpt"
    assert s["task"] =~ "Focus from Lili: val split"
    assert s["task"] =~ "dev/sessions/review-loss-drops-20-abcd/report.json"
    assert {:error, "review_running"} = Reviewer.request(Map.put(@r, "review_requests", [%{"state" => "running"}]), [])
  end

  test "invalid report: one nudge, then fail" do
    info = %{"result" => @r["id"], "req" => "c1", "attempts" => 0}
    assert :ignore = Reviewer.settled(nil, @rec, "done", nil, "t")
    assert :ignore = Reviewer.settled(info, @rec, "killed", nil, "t")
    assert {info2, [{:nudge, t}]} = Reviewer.settled(info, @rec, "done", %{"verdict" => "maybe"}, "t")
    assert t =~ "report.json"
    assert {nil, acts} = Reviewer.settled(info2, @rec, "done", nil, "t")
    assert {:finish, "failed"} in acts and {:kill, "review failed"} in acts
  end

  test "a report whose items are not objects is rejected instead of crashing, odd field shapes are printed" do
    info = %{"result" => @r["id"], "req" => "c1", "attempts" => 0}
    base = %{"result" => @r["id"], "verdict" => "pass", "summary" => "ok", "items" => ["not an object", 3]}
    assert {_, [{:nudge, _}]} = Reviewer.settled(info, @rec, "done", base, "t")

    odd = %{
      base
      | "items" => [%{"severity" => 1, "claim_part" => %{"a" => 1}, "finding" => nil, "evidence" => [1, %{"p" => "x"}]}]
    }

    assert {nil, acts} = Reviewer.settled(info, @rec, "done", Map.put(odd, "reproduced", ["yes"]), "t")
    assert {:post, _, md} = List.keyfind(acts, :post, 0)
    assert md =~ "- [1]"
  end

  test "valid report reviews the result and tells the root" do
    info = %{"result" => @r["id"], "req" => "c1", "attempts" => 0}

    rep = %{
      "result" => @r["id"],
      "verdict" => "fail",
      "reproduced" => "no",
      "summary" => "wrong split",
      "items" => [%{"severity" => "major", "claim_part" => "20%", "finding" => "test set", "evidence" => ["a.csv"]}]
    }

    assert {nil, acts} = Reviewer.settled(info, @rec, "done", rep, "t")
    assert {:review, rv} = List.keyfind(acts, :review, 0)
    assert {:root, root} = List.keyfind(acts, :root, 0)
    assert root =~ "verdict on R0001abcd: fail — wrong split. Lili decides"
    assert {:post, _, md} = List.keyfind(acts, :post, 0)
    assert md =~ "- [major] 20%: test set (a.csv)"

    r =
      @r
      |> Map.put("review_requests", [%{"id" => "c1", "state" => "running"}])
      |> Reviewer.apply_review(rv)
      |> Reviewer.finish("c1", "done")

    assert r["review"]["verdict"] == "fail"
    assert [%{"state" => "done"}] = r["review_requests"]
    human = Reviewer.apply_review(Map.put(@r, "review", %{"by" => "human"}), rv)
    assert human["review"] == %{"by" => "human"} and length(human["reviews"]) == 1
  end
end
