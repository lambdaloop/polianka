defmodule Polianka.Tools.Hub.AssumptionTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub

  @topic "tp_asm"
  defp proj(presence) do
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

    p = Polianka.Projection.apply(Polianka.Projection.new(), hello)
    Db.update(p, "topics", @topic, %{"presence" => presence})
  end

  defp ask(p, a),
    do:
      Hub.build(
        "hub_ask",
        Map.put_new(a, "takeaway", "which db?"),
        Hub.ctx(%{"req_id" => "01JD5Z8K7Q0000000000000001", "session_id" => "s_c", "topic" => @topic}, @topic, p)
      )

  @opts [%{"id" => "a", "label" => "sqlite"}, %{"id" => "b", "label" => "pg"}]

  # R13: no present/away modes; every ask opens a card and must carry a recommendation
  test "R13: away or present, a recommended ask opens a card (no instant assumption)" do
    for p <- ["away", "present"] do
      assert {:ok, [%{"type" => "ask.created"}], _} = ask(proj(p), %{"options" => @opts, "recommended" => "b"})
    end

    qs = [%{"id" => "q1", "question" => "x?", "options" => @opts, "recommended" => "a"}]
    assert {:ok, [%{"type" => "ask.created"}], _} = ask(proj("away"), %{"questions" => qs})
  end

  test "R13: an ask or question without a recommendation is refused" do
    assert {:error, e} = ask(proj("present"), %{"options" => @opts})
    assert e =~ "recommended: required"
    qs = [%{"id" => "q1", "question" => "x?", "options" => @opts}]
    assert {:error, e2} = ask(proj("present"), %{"questions" => qs})
    assert e2 =~ "questions[0].recommended: required"
  end
end
