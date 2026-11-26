defmodule Polianka.StartingStatusTest do
  # a session that is launching is stored as "starting" (not coerced to idle), so the sidebar shows it working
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

  defp base do
    Projection.new()
    |> Projection.apply(ev("topic.hello", %{"topic" => %{"id" => "t_1", "name" => "t"}, "gen" => 1}))
  end

  defp row(st), do: st |> Projection.rows("sessions") |> Enum.find(&(&1["id"] == "s_1"))

  test "a spawned session with status starting is stored as starting" do
    st =
      base()
      |> Projection.apply(
        ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w", "status" => "starting"}})
      )

    assert row(st)["status"] == "starting"
  end

  test "a session.status starting is kept, and the connect's idle replaces it" do
    st =
      base()
      |> Projection.apply(ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w"}}))
      |> Projection.apply(ev("session.status", %{"status" => "starting", "status_detail" => nil}))

    assert row(st)["status"] == "starting"

    st = Projection.apply(st, ev("session.status", %{"status" => "idle", "status_detail" => nil}))
    assert row(st)["status"] == "idle"
  end

  test "an unknown status is still coerced to idle" do
    st =
      base()
      |> Projection.apply(ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w"}}))
      |> Projection.apply(ev("session.status", %{"status" => "bogus", "status_detail" => nil}))

    assert row(st)["status"] == "idle"
  end
end
