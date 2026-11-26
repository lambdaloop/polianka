defmodule PoliankaWeb.TopicOverviewTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.TopicLive
  alias PoliankaWeb.TopicLive.Overview

  @raw %{
    sessions: [
      %{"id" => "n1", "name" => "manager", "last_update_at" => "2026-11-23T10:00:00Z"},
      %{"id" => "n2", "name" => "hidra-3d", "parent" => "n1", "last_update_at" => "2026-11-23T11:00:00Z"}
    ],
    results: [
      %{
        "id" => "r1",
        "node" => "n2",
        "claim" => "forecast halves error",
        "created_at" => "2026-11-23T09:00:00Z",
        "status" => "accepted",
        "key" => 1
      },
      %{
        "id" => "r2",
        "node" => "n2",
        "claim" => "narrower: only on held-out flies",
        "created_at" => "2026-11-23T10:00:00Z",
        "status" => "accepted",
        "supersedes" => "r1",
        "detail" => %{"version_kind" => "narrowed", "reason" => "train flies leak"}
      },
      %{
        "id" => "r3",
        "node" => "n2",
        "claim" => "lags help",
        "created_at" => "2026-11-23T08:00:00Z",
        "status" => "accepted",
        "detail" => %{"state" => "ruled_out", "reason" => "no gain"}
      }
    ],
    posts: [],
    attachments: [],
    worktrees: [],
    reports: [],
    blocks: [
      %{
        "session" => "n2",
        "kind" => "now",
        "body" => %{
          "done_when" => [
            %{"text" => "a", "state" => "done", "evidence" => "r_1"},
            "b",
            %{"text" => "c", "state" => "dropped", "note" => "moot"}
          ]
        }
      }
    ],
    ledger: [
      %{
        "id" => "L1",
        "type" => "agreement",
        "text" => "use held-out flies",
        "ts" => "2026-11-23T07:00:00Z",
        "status" => "active",
        "by_kind" => "human"
      },
      %{
        "id" => "L2",
        "type" => "assumption",
        "text" => "assume 5 lags",
        "ts" => "2026-11-23T08:00:00Z",
        "status" => "active",
        "by_kind" => "agent",
        "by_node" => "n2"
      },
      %{
        "id" => "L3",
        "type" => "assumption",
        "text" => "withdrawn one",
        "ts" => "2026-11-23T09:00:00Z",
        "status" => "reverted",
        "by_node" => "n2"
      }
    ]
  }

  test "stats: current claims, done-when without dropped items, last activity" do
    ov = Overview.build(@raw)
    assert %{claims: 1, commits: 0, dw: "1/2", last: "2026-11-23T11:00:00Z"} = ov.stats["n2"]
    assert Overview.line(ov.stats["n2"]) == "1 claim · done 1/2"
    assert Overview.line(ov.stats["n1"]) == ""
  end

  test "claims: every head across the topic, newest first, with the session name; narrowed and ruled out marked" do
    ov = Overview.build(@raw)
    assert Enum.map(ov.claims, & &1.id) == ["r2", "r3"]
    assert Enum.all?(ov.claims, &(&1.node_name == "hidra-3d"))
    html = render_component(&PoliankaWeb.ReportLive.Components.claims/1, cl: ov.claims, small: true)
    assert html =~ ~s(class="rp-b rp-cls sm")
    assert html =~ ~s(class="cl narrow nomedia")
    assert html =~ "hidra-3d"
    assert html =~ "<s>lags help</s>"
  end

  test "claims are answer-first inside a session, sessions by newest claim" do
    claims =
      Overview.build(%{@raw | reports: [%{"session" => "n2", "report" => %{"answer" => ["r3"]}}]}).claims

    assert Enum.map(claims, & &1.id) == ["r3", "r2"]
    assert [%{ans: true}, %{ans: false}] = claims

    two = %{
      @raw
      | sessions: @raw.sessions,
        results:
          @raw.results ++
            [
              %{
                "id" => "r9",
                "node" => "n1",
                "claim" => "newest elsewhere",
                "created_at" => "2026-11-23T12:00:00Z",
                "status" => "accepted"
              }
            ]
    }

    ids = Overview.build(two).claims |> Enum.map(& &1.id)
    assert hd(ids) == "r9"
    assert tl(ids) == ["r2", "r3"]

    html =
      render_component(&PoliankaWeb.ReportLive.Components.claims/1,
        cl: Overview.build(%{@raw | reports: [%{"session" => "n2", "report" => %{"answer" => ["r3"]}}]}).claims,
        small: true
      )

    assert html =~ "cl-ans"
  end

  test "decisions: active agreements and assumptions, newest first, who decided, Override on assumptions" do
    ov = Overview.build(@raw)

    assert [%{id: "L2", who: "assumed by hidra-3d", assumed: true}, %{id: "L1", who: "you", assumed: false}] =
             ov.decisions

    html = render_component(&TopicLive.decisions/1, ds: ov.decisions)
    assert html =~ "Override ›"
    assert html =~ ~s(href="/n/n2")
    refute html =~ "withdrawn one"
  end

  test "session rows show the stat line and no mode badge" do
    ov = Overview.build(@raw)
    html = render_component(&TopicLive.tree_nodes/1, nodes: TopicLive.tree(@raw.sessions), stats: ov.stats)
    assert html =~ "1 claim · done 1/2"
    refute html =~ "ht-mode"
  end
end
