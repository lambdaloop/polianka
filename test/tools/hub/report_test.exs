defmodule Polianka.Tools.Hub.ReportTest do
  # report_update validation, block cap, pins, diff line and outline (TS runtime/reports.ts:341-479)
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub
  alias Polianka.Tools.Hub.Report

  defp build(tool, args, ctx) do
    {:ok, parsed} = Polianka.Boundary.ToolCall.parse(tool, args)
    Hub.build(tool, parsed, ctx)
  end

  @topic "tp_rep"
  @none %{posts: MapSet.new(), results: MapSet.new()}

  defp proj do
    at = "2024-11-20T00:00:00Z"

    hello = %{
      "id" => "hello",
      "seq" => 0,
      "rowid" => 0,
      "type" => "topic.hello",
      "topic" => @topic,
      "ts" => at,
      "received_at" => at,
      "payload" => %{"topic" => %{"id" => @topic, "name" => "t", "root_session" => "s_root", "host" => "h"}}
    }

    Polianka.Projection.apply(Polianka.Projection.new(), hello)
  end

  defp ctx,
    do: Hub.ctx(%{"req_id" => "01JD5Z8K7Q0000000000000001", "session_id" => "s_c", "topic" => @topic}, @topic, proj())

  test "an empty call is refused" do
    assert {:error, "report_update needs ops" <> _} = build("report_update", %{}, ctx())
  end

  test "bad ops refuse the whole update with one line per error" do
    a = %{
      "ops" => [
        %{"op" => "zap"},
        %{"op" => "add", "kind" => "claim", "text" => "x", "label" => "maybe"},
        %{"op" => "add"},
        %{"op" => "remove", "id" => "nope"},
        %{"op" => "add", "kind" => "figure"}
      ]
    }

    assert {:error, msg} = build("report_update", a, ctx())
    assert msg =~ "report_update refused, nothing changed:"
    assert msg =~ "op 1 (zap): op must be set, add, remove or move"
    assert msg =~ "label must be observed, inferred or speculative"
    assert msg =~ "op 3 (add): add needs a kind"
    assert msg =~ "op 4 (remove nope): no block nope"
    assert msg =~ "a figure needs a caption"
  end

  test "a valid update emits diff line, changed blocks and returns the outline" do
    a = %{
      "body" => "hello world",
      "ops" => [%{"op" => "add", "kind" => "claim", "text" => "it works", "label" => "observed"}],
      "result" => "done  well"
    }

    assert {:ok, [ev], %{"text" => text, "details" => d}} = build("report_update", a, ctx())
    p = ev["payload"]
    assert p["rev"] == 1 and p["diff_line"] == "+1 claim · +1 text · result line changed"
    assert p["changed_blocks"] == ["claim-1", "text-1"]
    assert p["report"]["result"] == "done well"
    assert d["diff_line"] == p["diff_line"]
    assert text =~ "report v1 · +1 claim"
    assert text =~ "- claim-1 [claim] [observed] it works"
  end

  test "a speculative claim can't be the result line; pins are capped" do
    a = %{
      "ops" => [%{"op" => "add", "kind" => "claim", "text" => "guess", "label" => "speculative"}],
      "result" => "guess"
    }

    assert {:error, msg} = Report.update(nil, "s", a, @none, "t")
    assert msg =~ "is speculative"
    assert {:error, m2} = Report.update(nil, "s", %{"pin" => ~w(p_1 p_2 p_3 p_4)}, @none, "t")
    assert m2 =~ "at most 3"
  end

  test "answer names up to 3 of your claims and is stored as the doc answer; [] clears it" do
    own = %{posts: MapSet.new(), results: MapSet.new(["r_1", "r_2"])}
    assert {:error, m} = Report.update(nil, "s", %{"answer" => ~w(r_1 r_2 r_3 r_4)}, own, "t")
    assert m =~ "answer names at most 3"
    assert {:ok, r} = Report.update(nil, "s", %{"answer" => ["r_1"]}, own, "t")
    assert r.doc["answer"] == ["r_1"]
    assert r.diff_line =~ "answer cites 1"
    assert {:ok, r2} = Report.update(r.doc, "s", %{"answer" => []}, own, "t")
    refute Map.has_key?(r2.doc, "answer")
  end

  test "a block id longer than 40 chars or a number is checked against the id it is stored under" do
    long = String.duplicate("a", 50)
    add = fn id -> %{"op" => "add", "kind" => "text", "id" => id, "md" => "x"} end
    assert {:ok, r} = Report.update(nil, "s", %{"ops" => [add.(long)]}, @none, "t")
    assert {:error, m} = Report.update(r.doc, "s", %{"ops" => [add.(long)]}, @none, "t")
    assert m =~ "exists; use set"
    assert {:ok, r2} = Report.update(nil, "s", %{"ops" => [add.(7)]}, @none, "t")
    assert {:error, m2} = Report.update(r2.doc, "s", %{"ops" => [add.(7)]}, @none, "t")
    assert m2 =~ "exists; use set"
  end

  test "more than 12 blocks fold the oldest text blocks into history" do
    doc = %{
      "rev" => 1,
      "blocks" => for(i <- 1..12, do: %{"id" => "text-#{i}", "kind" => "text", "md" => "x", "rev" => 1}),
      "folded" => []
    }

    assert {:ok, r} = Report.update(doc, "s", %{"body" => "new"}, @none, "t")
    assert length(r.doc["blocks"]) == 12
    assert [%{"id" => "text-1"}] = r.doc["folded"]
    assert Report.outline(r.doc) =~ "(1 older block(s) folded into history)"
  end
end
