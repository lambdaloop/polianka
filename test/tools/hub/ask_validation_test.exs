defmodule Polianka.Tools.Hub.AskValidationTest do
  # hub_ask validation parity with TS asks.ts validateAsk/normalizeQuestions
  use ExUnit.Case, async: true
  alias Polianka.Tools.Hub

  @topic "tp_ask"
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

  test "every failed rule is reported at once" do
    a = %{
      "takeaway" => String.duplicate("x", 121),
      "body" => String.duplicate("b", 4001),
      "evidence" => Enum.to_list(1..7),
      "options" => ["a", "a"],
      "recommended" => "z",
      "blocking" => true,
      "allow_free_text" => false
    }

    assert {:error, msg} = Hub.build("hub_ask", a, ctx())

    for frag <- [
          "takeaway: state the decision",
          "body: at most 4000",
          "evidence: at most 6",
          "option ids must be unique",
          "recommended: pick one option id",
          "meanwhile: say what"
        ],
        do: assert(msg =~ frag, frag)
  end

  test "question sets are checked per question" do
    a = %{
      "takeaway" => "two things",
      "options" => ["x"],
      "questions" => [
        %{"id" => "q", "question" => "", "options" => ["a", "b"], "recommended" => ["a", "b"]},
        %{"id" => "q", "question" => "ok?", "options" => ["a"], "recommended" => "c"}
      ]
    }

    assert {:error, msg} = Hub.build("hub_ask", a, ctx())

    for frag <- [
          "options: put the options inside questions[]",
          "questions[0].question",
          "questions[0].recommended: several only for multi",
          "questions[1].recommended: pick option id(s)",
          "question ids must be unique"
        ],
        do: assert(msg =~ frag, frag)
  end

  test "a valid ask still opens" do
    assert {:ok, [%{"type" => "ask.created"}], _} =
             Hub.build("hub_ask", %{"takeaway" => "which?", "options" => ["a", "b"], "recommended" => "a"}, ctx())
  end

  test "an approval-class ask (publish) goes to the manager, which may only decline it" do
    a = %{
      "takeaway" => "push it?",
      "irreversible_class" => "publish",
      "options" => ["yes", "no"],
      "recommended" => "yes",
      "meanwhile" => "nothing else: blocked on this"
    }

    assert {:ok, [%{"type" => "ask.created", "payload" => card}], _} = Hub.build("hub_ask", a, ctx())
    assert card["route"] == "manager"
    assert card["refusal"] =~ "no command"
  end
end
