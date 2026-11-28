defmodule Polianka.Broker.SessionActionGrantTest do
  use ExUnit.Case, async: true
  alias Polianka.Actions.Decl
  alias Polianka.Broker.Grants

  @moduletag :tmp_dir

  defp covers?(path, topic, sid) do
    Enum.any?(Grants.action_grants(topic, path), &Decl.grant_covers?(&1, "deploy", %{}, nil, sid))
  end

  defp grant(path, wh, sid) do
    p =
      Grants.created_payload(%{
        "class" => "topic_action",
        "scope" => %{"actions" => ["deploy"]},
        "topic" => "T1",
        "by" => "human",
        "when" => wh,
        "session" => sid
      })

    Grants.record(path, p)
  end

  test "a this-session grant covers only the session that took the card", %{tmp_dir: dir} do
    path = Path.join(dir, "grants.json")
    grant(path, "session", "s_a")
    assert covers?(path, "T1", "s_a")
    refute covers?(path, "T1", "s_b")
    refute covers?(path, "T1", nil)
  end

  test "a this-topic grant covers every session of the topic", %{tmp_dir: dir} do
    path = Path.join(dir, "grants.json")
    grant(path, "topic", "s_a")
    assert covers?(path, "T1", "s_a")
    assert covers?(path, "T1", "s_b")
  end
end
