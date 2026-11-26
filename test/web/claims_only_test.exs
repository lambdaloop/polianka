defmodule PoliankaWeb.ClaimsOnlyTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.ReportLive.Model

  defp it(id, o \\ []) do
    Map.merge(
      %{
        id: id,
        kind: "post",
        level: "fyi",
        at: "2026-11-21T10:00:00Z",
        takeaway: "t #{id}",
        text: nil,
        figures: [],
        tables: [],
        files: 0,
        docs: [],
        key: false,
        status: nil,
        cl: %{
          title: "t #{id}",
          summary: nil,
          full: nil,
          method: nil,
          limitations: [],
          ruled_out: [],
          label: nil,
          state: "current",
          reason: nil,
          v: 1,
          versions: []
        }
      },
      Map.new(o)
    )
  end

  test "evidence makes a claim, none makes a note, deploy and plan posts are notes" do
    items = [
      it("fig", figures: [%{}]),
      it("tab", tables: [%{}]),
      it("file", files: 1),
      it("txt", takeaway: "just thinking"),
      it("dep", takeaway: "deployed 3a6c597 · healthy"),
      it("hot", takeaway: "Hot-reload of 1ca9c44 done"),
      it("plan", level: "plan", figures: [%{}], takeaway: "plan"),
      it("rep", kind: "report")
    ]

    {cl, notes, rest} = Model.classify(items, [])
    assert Enum.map(cl, & &1.id) == ~w(fig tab file)

    assert Enum.map(notes, &{&1.id, &1.kind}) == [
             {"txt", "note"},
             {"dep", "update"},
             {"hot", "update"},
             {"plan", "note"}
           ]

    assert Enum.map(rest, & &1.id) == ["rep"]
    assert Enum.all?(cl, &(&1.cl.from_post and &1.key == false))
  end

  test "a result cited by the answer is a claim without evidence and is marked key; a rejected one is ruled out" do
    items = [
      it("r1", kind: "result", takeaway: "cited"),
      it("r2", kind: "result", figures: [%{}], status: "rejected"),
      it("r3", kind: "result")
    ]

    {cl, notes, _} = Model.classify(items, ["r1"])
    assert Enum.map(cl, &{&1.id, &1.key}) == [{"r1", true}, {"r2", false}]
    assert %{state: "ruled_out", reason: "retracted"} = Enum.find(cl, &(&1.id == "r2")).cl
    assert [%{id: "r3"}] = notes
  end

  test "answer_ids: report answer, else pins, else key results" do
    items = [it("a", kind: "result", key: true), it("b"), it("c", kind: "result")]
    assert Model.answer_ids(%{"answer" => ["c", "zz"]}, items) == ["c"]
    assert Model.answer_ids(%{"pin" => ["b"]}, items) == ["b"]
    assert Model.answer_ids(%{}, items) == ["a"]
    assert Model.answer_text(["c"], [%{id: "c", cl: %{title: "the answer"}}]) == "the answer"
  end
end
