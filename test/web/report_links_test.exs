defmodule PoliankaWeb.ReportLinksTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.ReportLive.{Links, Model}
  alias PoliankaWeb.TopicLive.Overview

  @r1 %{"id" => "r_claimA1", "node" => "nA", "claim" => "loss drops 20%", "created_at" => "2026-11-23T10:00:00Z"}
  @r2 %{
    "id" => "r_claimA2",
    "node" => "nA",
    "claim" => "loss drops 20% on small sets",
    "supersedes" => "r_claimA1",
    "created_at" => "2026-11-23T12:00:00Z",
    "detail" => %{"version_kind" => "narrowed", "reason" => "large sets flat"}
  }
  @rb %{
    "id" => "r_claimB1",
    "node" => "nB",
    "claim" => "we use the new loss",
    "created_at" => "2026-11-23T11:00:00Z",
    "provenance" => %{"evidence" => [%{"type" => "result", "ref" => "r_claimA1"}]}
  }
  @post %{"id" => "p1", "node" => "nC", "text" => "building on r_claimA2", "created_at" => "2026-11-23T13:00:00Z"}

  test "a cited result id is a uses link at the cited version; a newer version makes it stale" do
    ls = Links.uses([@r1, @r2, @rb], [@post])
    b = Enum.find(ls, &(&1.from == "nB"))
    assert %{to: "nA", claim_id: "r_claimA1", claim_v: 1, cur_v: 2, kind: "narrowed", head: "r_claimA2"} = b
    assert Links.stale?(b)
    assert Links.stale_line(b) =~ "uses v1 of loss drops 20% on small sets, now v2 narrowed: large sets flat"
    c = Enum.find(ls, &(&1.from == "nC"))
    assert c.claim_v == 2 and not Links.stale?(c)
    refute Enum.any?(ls, &(&1.from == "nA"))
  end

  test "dependent session gets a Problems line and a Connected uses row; the owner gets used by" do
    ss = [%{"id" => "nA", "name" => "alpha"}, %{"id" => "nB", "name" => "beta"}]
    raw = %{node: %{"id" => "nB"}, sessions: ss, topic_results: [@r1, @r2, @rb], topic_posts: []}
    f = Model.footer(raw)
    assert [%{text: "uses v1 of" <> _, res: "from alpha"}] = f.problems
    assert Enum.any?(f.connected, &(&1.rel == "uses" and &1.id == "nA"))
    fa = Model.footer(%{raw | node: %{"id" => "nA"}})
    assert fa.problems == []
    assert Enum.any?(fa.connected, &(&1.rel == "used by" and &1.name =~ "beta (v1 of"))
  end

  test "topic overview has one dim line per stale use" do
    ov = Overview.build(%{sessions: [%{"id" => "nB", "name" => "beta"}], results: [@r1, @r2, @rb], posts: [@post]})
    assert [%{node: "nB", text: "beta uses v1 of" <> _}] = ov.stale
  end

  test "B169: a topic with a thousand results and posts is scanned in one pass" do
    results =
      for n <- 1..1_000,
          do: %{
            "id" => "r_bulkid#{n}",
            "node" => "n#{rem(n, 7)}",
            "claim" => "claim #{n}",
            "created_at" => "2026-11-23T10:00:00Z"
          }

    posts = for n <- 1..1_000, do: %{"id" => "p#{n}", "node" => "q#{rem(n, 5)}", "text" => "building on r_bulkid#{n}"}
    {us, ls} = :timer.tc(fn -> Links.uses(results, posts) end)
    assert length(ls) == 1_000
    assert us < 1_000_000
  end
end
