defmodule Polianka.Projection.ManagerRouteAskTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Projection.Inbox

  defp ev(payload) do
    %{
      "id" => "e_" <> Integer.to_string(System.unique_integer([:positive])),
      "topic" => "t_1",
      "seq" => nil,
      "node" => "s_1",
      "gen" => 1,
      "ts" => "2026-12-01T00:00:00.000Z",
      "received_at" => "2026-12-01T00:00:00.000Z",
      "type" => "ask.created",
      "class" => nil,
      "takeaway" => nil,
      "origin" => "ext",
      "v" => 1,
      "payload" => payload
    }
  end

  defp publish_ask(id, extra) do
    Map.merge(
      %{
        "id" => id,
        "session" => "s_1",
        "takeaway" => "Push the probe branch?",
        "irreversible_class" => "publish",
        "options" => ["once", "deny"],
        "blocking" => true,
        "auto_assume" => false,
        "argv" => ["git", "push", "origin", "HEAD"],
        "cwd" => "/tmp"
      },
      extra
    )
  end

  defp ask_row(st, id), do: Enum.find(Projection.rows(st, "asks"), &(&1["id"] == id))

  test "a publish card the manager answers keeps its route on the stored row and gets the manager floor" do
    st = Projection.apply(Projection.new(), ev(publish_ask("a_routed", %{"route" => "manager"})))
    row = ask_row(st, "a_routed")

    assert row["access"]["route"] == "manager"
    assert {"fyi", _, "floor:A.manager_route", _} = Inbox.floor_for_ask(st, row)
  end

  test "a publish card with no route stays a card for Lili, without the manager floor" do
    st = Projection.apply(Projection.new(), ev(publish_ask("a_plain", %{})))
    row = ask_row(st, "a_plain")

    assert row["access"] == nil
    refute match?({"fyi", _, "floor:A.manager_route", _}, Inbox.floor_for_ask(st, row))
  end
end
