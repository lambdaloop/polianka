defmodule PoliankaWeb.ReportFooterTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.ReportLive.{Model, Components}

  @raw %{
    node: %{
      "id" => "s1",
      "parent" => "m0",
      "status" => "working",
      "last_turn_outcome" => "errored",
      "last_turn_at" => "2026-11-23T10:00:00Z"
    },
    sessions: [
      %{"id" => "m0", "name" => "manager"},
      %{"id" => "s1", "name" => "me", "parent" => "m0"},
      %{"id" => "k1", "name" => "kid", "parent" => "s1"}
    ],
    ledger: [
      %{
        "id" => "L1",
        "type" => "assumption",
        "text" => "use sqlite",
        "ts" => "2026-11-23T09:00:00Z",
        "status" => "active",
        "by_kind" => "agent",
        "qid" => "a1"
      },
      %{
        "id" => "L2",
        "type" => "agreement",
        "text" => "keep pages",
        "ts" => "2026-11-23T11:00:00Z",
        "status" => "active"
      },
      %{"id" => "L3", "type" => "assumption", "text" => "old", "ts" => "2026-11-23T08:00:00Z", "status" => "superseded"}
    ],
    asks: [
      %{"id" => "a1", "status" => "answered", "takeaway" => "which db", "answer" => %{"text" => "sqlite"}},
      %{
        "id" => "a2",
        "status" => "answered",
        "takeaway" => "which plot",
        "answer" => %{"text" => "violin"},
        "closed_at" => "2026-11-23T12:00:00Z"
      }
    ],
    watches: [
      %{
        "id" => "w1",
        "name" => "train",
        "state" => "failed",
        "end_reason" => "OOM, resubmitted",
        "ended_at" => "2026-11-23T07:00:00Z",
        "spec" => %{"kind" => "job", "jobs" => ["1", "2"]}
      },
      %{"id" => "w2", "name" => "eval", "state" => "armed", "spec" => %{}}
    ],
    intents: [
      %{
        "id" => "i1",
        "action" => "upload",
        "outcome" => "failed",
        "summary" => "copy",
        "began_at" => "2026-11-23T06:00:00Z"
      }
    ]
  }

  test "footer assembles choices, connections, problems and compute" do
    f = Model.footer(@raw)
    assert Enum.map(f.choices, & &1.text) == ["which plot → violin", "keep pages", "use sqlite"]
    assert Enum.map(f.choices, & &1.who) == ["you", "you", "assumed"]
    assert [%{rel: "started by", name: "manager"}, %{rel: "started", name: "kid"}] = f.connected

    assert [
             %{text: "turn errored", res: "recovered"},
             %{text: "train failed", res: "OOM, resubmitted"},
             %{text: "upload failed: copy", res: nil}
           ] = f.problems

    assert f.compute == %{jobs: 2, watches: 2, running: 1}
  end

  test "footer renders its blocks and nothing when empty" do
    html = render(Model.footer(@raw))
    assert html =~ "Choices made · 3"
    assert html =~ ~s(href="/n/k1/report")
    assert html =~ "→ unresolved"
    assert html =~ "2 jobs · 2 watches · 1 running"
    assert render(Model.footer(%{node: %{"id" => "x"}})) |> String.trim() == ""
  end

  defp render(f),
    do: Components.footblocks(%{f: f, __changed__: nil}) |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()

  test "ledger fields holding maps or lists do not crash the footer (manager report 500)" do
    raw =
      Map.put(@raw, :ledger, [
        %{
          "id" => "L9",
          "type" => "agreement",
          "text" => %{"text" => "keep pages"},
          "why" => %{"source" => "chat"},
          "ts" => "2026-11-23T11:00:00Z",
          "status" => "active"
        },
        %{
          "id" => "L8",
          "type" => "assumption",
          "text" => ["a", "b"],
          "why" => 3,
          "ts" => "2026-11-23T10:00:00Z",
          "status" => "active"
        }
      ])

    f = Model.footer(raw)
    assert Enum.any?(f.choices, &(&1.text == "keep pages" and &1.why == nil))
    assert Enum.any?(f.choices, &(&1.text == "a; b" and &1.why == "3"))
    assert Model.one(%{"x" => 1}) == nil and Model.one({:t, 1}) == nil
  end
end
