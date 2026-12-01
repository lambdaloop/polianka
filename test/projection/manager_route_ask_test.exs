defmodule Polianka.Projection.ManagerRouteAskTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Projection.Inbox
  alias Polianka.Tools.Hub.BrokerCards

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

  test "the stored row keeps the command, cwd and paths that the manager's check reads" do
    payload = publish_ask("a_run", %{"route" => "manager", "paths" => ["/tmp/remote.git"]})
    row = ask_row(Projection.apply(Projection.new(), ev(payload)), "a_run")

    assert row["argv"] == ["git", "push", "origin", "HEAD"]
    assert row["cwd"] == "/tmp"
    assert row["paths"] == ["/tmp/remote.git"]
  end

  test "the manager may answer once a routed publish inside the bounds, from the stored row" do
    row = ask_row(Projection.apply(Projection.new(), ev(publish_ask("a_once", %{"route" => "manager"}))), "a_once")

    assert {:ok, %{kind: "publish"}} = BrokerCards.check(row, "publish", "once", %{topic: "t_1"})
  end

  test "a routed publish outside the bounds is refused from the stored row" do
    forced = ["git", "push", "--force", "origin", "HEAD"]
    payload = publish_ask("a_far", %{"route" => "manager", "argv" => forced})
    row = ask_row(Projection.apply(Projection.new(), ev(payload)), "a_far")

    assert {:error, _} = BrokerCards.check(row, "publish", "once", %{topic: "t_1"})
  end
end
