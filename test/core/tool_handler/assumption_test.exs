defmodule Polianka.Core.ToolHandler.AssumptionTest do
  # R22: hub_ask while Lili is away with a recommendation becomes an assumption (root.ts makeAssumption)
  use ExUnit.Case, async: true
  alias Polianka.Core.ToolHandler.Tools
  alias Polianka.Projection.Db

  @topic "tp_asm"
  defp proj(presence) do
    at = "2024-11-20T00:00:00Z"
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "t", "root_session" => "s_root", "host" => "h"}}}
    p = Polianka.Projection.apply(Polianka.Projection.new(), hello)
    Db.update(p, "topics", @topic, %{"presence" => presence})
  end

  defp ask(p, a), do: Tools.build("hub_ask", Map.put_new(a, "takeaway", "which db?"),
    Tools.ctx(%{"req_id" => "01JD5Z8K7Q0000000000000001", "session_id" => "s_c", "topic" => @topic}, @topic, p))

  @opts [%{"id" => "a", "label" => "sqlite"}, %{"id" => "b", "label" => "pg"}]

  test "away + recommended -> ledger assumption and assumption.made, no ask" do
    assert {:ok, evs, %{"text" => text}} = ask(proj("away"), %{"options" => @opts, "recommended" => "b"})
    types = Enum.map(evs, & &1["type"])
    assert types == ["ledger.appended", "assumption.made"]
    assert hd(evs)["payload"]["entry"]["type"] == "assumption"
    assert text =~ "Lili is away. Proceed with option b (\"pg\")"
  end

  test "question sets assume per question" do
    qs = [%{"id" => "q1", "question" => "x?", "options" => @opts, "recommended" => "a"},
          %{"id" => "q2", "question" => "y?", "options" => @opts, "recommended" => ["a", "b"], "multi" => true}]
    assert {:ok, evs, %{"text" => text}} = ask(proj("away"), %{"questions" => qs})
    assert Enum.count(evs, &(&1["type"] == "assumption.made")) == 2
    assert text =~ "q2: a+b"
  end

  test "present, no recommendation, or irreversible still opens an ask" do
    for {p, a} <- [{"present", %{"options" => @opts, "recommended" => "b"}}, {"away", %{"options" => @opts}},
                   {"away", %{"options" => @opts, "recommended" => "b", "auto_assume" => false}}] do
      assert {:ok, [%{"type" => "ask.created"}], _} = ask(proj(p), a)
    end
  end
end
