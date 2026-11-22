defmodule Polianka.Core.ToolHandler.AskValidationTest do
  # R25: hub_ask validation (asks.ts MAX_OPEN_PER_SESSION 6, MAX_QUESTIONS 8, AGENT_IRREVERSIBLE)
  use ExUnit.Case, async: true
  alias Polianka.Core.ToolHandler.Tools
  alias Polianka.Projection.Db

  @topic "tp_ask"
  defp proj(asks \\ []) do
    at = "2024-11-20T00:00:00Z"
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "t", "root_session" => "s_root", "host" => "h"}}}
    p = Polianka.Projection.apply(Polianka.Projection.new(), hello)
    Enum.reduce(asks, p, fn a, p -> Db.replace(p, "asks", a) end)
  end

  defp ctx(p), do: Tools.ctx(%{"req_id" => "01JD5Z8K7Q0000000000000001", "session_id" => "s_c", "topic" => @topic}, @topic, p)

  defp ask(p, a), do: Tools.build("hub_ask", Map.put_new(a, "takeaway", "which?"), ctx(p))

  test "a seventh open ask is refused, other sessions' asks do not count" do
    mine = for i <- 1..6, do: %{"id" => "a#{i}", "session" => "s_c", "status" => "open"}
    assert {:error, "hub_ask: too_many_open_asks" <> _} = ask(proj(mine), %{})
    other = Enum.map(mine, &Map.put(&1, "session", "s_x"))
    assert {:ok, _, _} = ask(proj(other), %{})
    closed = Enum.map(mine, &Map.put(&1, "status", "answered"))
    assert {:ok, _, _} = ask(proj(closed), %{})
  end

  test "questions capped at 8 and not combined with an irreversible class" do
    q = fn n -> for i <- 1..n, do: %{"id" => "q#{i}", "question" => "?", "options" => ["a", "b"]} end
    assert {:ok, _, _} = ask(proj(), %{"questions" => q.(8)})
    assert {:error, msg} = ask(proj(), %{"questions" => q.(9)})
    assert msg =~ "give 1-8 questions"
    assert {:error, _} = ask(proj(), %{"questions" => []})
    assert {:error, msg} = ask(proj(), %{"questions" => q.(1), "irreversible_class" => "upload"})
    assert msg =~ "single question"
  end

  test "agents may only raise data_delete, publish, upload; reserved classes name their tool" do
    for c <- ~w(data_delete publish upload), do: assert({:ok, _, _} = ask(proj(), %{"irreversible_class" => c}))
    assert {:error, msg} = ask(proj(), %{"irreversible_class" => "access"})
    assert msg =~ "created by hub_access_request"
    assert {:error, msg} = ask(proj(), %{"irreversible_class" => "nuke"})
    assert msg =~ "unknown class nuke"
    assert {:error, msg} = ask(proj(), %{"action" => %{"cmd" => "x"}})
    assert msg =~ "action: only for"
  end
end
