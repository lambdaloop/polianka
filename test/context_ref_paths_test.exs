defmodule Polianka.ContextRefPathsTest do
  @moduledoc "Every display and storage path drops a letter-suffixed label (the real jcode format), not only the plain digit form."
  use ExUnit.Case, async: true

  alias Polianka.Boundary.ToolArgs
  alias Polianka.ContextRef, as: C
  alias PoliankaWeb.Read.Nodes
  alias PoliankaWeb.SessionLive.{ThinkSum, ToolSummary}

  @real "[context-ref: m06065b]"
  @sized "[context-ref: m06065b · 8.2K bash]"

  defp stream(chunks) do
    {out, held} =
      Enum.reduce(chunks, {"", ""}, fn ch, {acc, h} ->
        {s, h} = C.push(h, ch)
        {acc <> s, h}
      end)

    out <> C.flush(held)
  end

  test "strip drops the real letter-suffixed label, plain and sized" do
    assert C.strip("done " <> @real) == "done"
    assert C.strip("a " <> @sized <> " b") == "a b"
    assert C.strip("talks about [context-ref: mx]") == "talks about [context-ref: mx]"
  end

  test "streaming: a letter-suffixed label cut at every position is dropped" do
    for text <- ["hi " <> @real <> " there", "x " <> @sized <> " y"] do
      want = C.strip(text)
      g = String.graphemes(text)

      for i <- 1..(length(g) - 1) do
        {a, b} = Enum.split(g, i)
        assert stream([Enum.join(a), Enum.join(b)]) == want, "cut at #{i}: #{text}"
      end
    end
  end

  test "strip_deep cleans every string in a nested claim and keeps structs" do
    at = ~U[2026-11-27 01:00:00Z]

    claim = %{
      "text" => "fine " <> @real,
      "n" => 3,
      "at" => at,
      "tables" => [%{"rows" => [["cell " <> @sized]]}]
    }

    assert C.strip_deep(claim) == %{
             "text" => "fine",
             "n" => 3,
             "at" => at,
             "tables" => [%{"rows" => [["cell"]]}]
           }
  end

  test "tool args are cleaned at ingress, from a map and from JSON text" do
    assert {:ok, a} = ToolArgs.parse_tool_args(%{text: "hi " <> @real, intent: "run " <> @sized})
    assert a == %{"text" => "hi", "intent" => "run"}

    assert {:ok, %{"message" => "m"}} = ToolArgs.parse_tool_args(~s({"message": "m #{@real}"}))
  end

  test "claim entries read back from the store are cleaned on every string field" do
    entry = %{
      "kind" => "claim",
      "text" => "ok " <> @real,
      "summary" => "s " <> @sized,
      "tables" => [%{"title" => "t " <> @real, "rows" => [["r " <> @real]]}]
    }

    out = Nodes.clean_entry(entry)
    refute inspect(out) =~ "context-ref"
    assert out["text"] == "ok"
    assert out["summary"] == "s"
  end

  test "tool row summary never shows a label" do
    refute ToolSummary.tool_key("hub_claim", %{"text" => "ok " <> @real}, nil) =~ "context-ref"
    assert ToolSummary.tool_key(nil, nil, "step " <> @real) == "step"

    row = ToolSummary.tool_key("read", %{"file_path" => "a.ex", "intent" => "look " <> @sized}, nil)
    assert row == "look"
    refute row =~ "context-ref"
  end

  test "thinking line fallback never shows a label" do
    assert ThinkSum.first_sentence("Planning the fix " <> @real) == "Planning the fix"
    refute ThinkSum.shown("Planning the fix " <> @real) =~ "context-ref"
  end

  test "one-line report text drops a label and a label-only value reads as empty" do
    assert PoliankaWeb.ReportLive.Model.Util.one("Claim text " <> @real) == "Claim text"
    assert PoliankaWeb.ReportLive.Model.Util.one(@real) == nil
  end

  test "reviewer note and posted review never carry a label" do
    info = %{"result" => "r1", "attempts" => 0}
    rec = %{"id" => "s1", "name" => "rev", "model" => "m", "thinking" => "high"}

    rep = %{
      "result" => "r1",
      "verdict" => "pass",
      "reproduced" => true,
      "items" => [],
      "summary" => "Looks right " <> @real
    }

    {nil, actions} = Polianka.Review.Reviewer.settled(info, rec, "done", rep, 0)
    {:review, review} = Enum.find(actions, &match?({:review, _}, &1))
    assert review["note"] == "Looks right"

    {:post, takeaway, md} = Enum.find(actions, &match?({:post, _, _}, &1))
    refute takeaway =~ "context-ref"
    refute md =~ "context-ref"
  end
end
