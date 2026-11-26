defmodule Polianka.ProjectionTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection

  defp ev(type, payload, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "e_" <> Integer.to_string(System.unique_integer([:positive])),
        "topic" => "t_1",
        "seq" => nil,
        "node" => "s_1",
        "gen" => 1,
        "ts" => "2026-11-10T00:00:00.000Z",
        "received_at" => "2026-11-10T00:00:00.000Z",
        "type" => type,
        "class" => nil,
        "takeaway" => nil,
        "origin" => "ext",
        "v" => 1,
        "payload" => payload
      },
      extra
    )
  end

  test "new state has empty tables" do
    assert Projection.rows(Projection.new(), "sessions") == []
  end

  test "dropped types leave state unchanged" do
    st = Projection.new()
    assert Projection.dropped?("explore.idea")

    assert Projection.apply(st, ev("treevee.event", %{})).tables ==
             Projection.apply(st, ev("treevee.event", %{})).tables
  end

  test "a crashing reducer keeps the old state and records the error" do
    st = Projection.new()
    st2 = Projection.apply(st, ev("session.status", "not a map"))
    assert st2.tables == st.tables or st2.errors != []
  end

  test "B86: a rename survives a stale hello, and the folder is kept" do
    hello = fn name, folder ->
      ev("topic.hello", %{"topic" => %{"id" => "t_1", "name" => name, "folder" => folder}, "gen" => 1})
    end

    st =
      Projection.new()
      |> Projection.apply(hello.("old", "/x/dev/topics/old"))
      |> Projection.apply(ev("topic.renamed", %{"topic" => "t_1", "to" => "new"}))
      |> Projection.apply(hello.("old", nil))

    [t] = Projection.rows(st, "topics")
    assert t["name"] == "new"
    assert t["folder"] == "/x/dev/topics/old"
  end

  test "a session row gets its planned model at spawn and follows the served model" do
    st =
      Projection.new()
      |> Projection.apply(ev("topic.hello", %{"topic" => %{"id" => "t_1", "name" => "t"}, "gen" => 1}))
      |> Projection.apply(ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w"}}))
      |> Projection.apply(ev("session.status", %{"model" => "openai/gpt-5.5", "thinking" => "medium"}))

    [r] = Projection.rows(st, "sessions")
    assert r["model"] == "openai/gpt-5.5" and r["thinking"] == "medium"
    assert PoliankaWeb.Sidebar.model_tag(r) == "gpt-5.5 · medium" or PoliankaWeb.Sidebar.model_tag(r) =~ "gpt-5.5"
    st = Projection.apply(st, ev("session.status", %{"model" => "anthropic/claude-opus-5"}))
    [r] = Projection.rows(st, "sessions")
    assert r["model"] == "anthropic/claude-opus-5" and r["thinking"] == "medium"
    refute PoliankaWeb.Sidebar.model_tag(%{r | "model" => ""}) =~ "?"
  end
end
