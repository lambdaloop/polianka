defmodule Polianka.PickQueuedTest do
  # A pick jcode parks for its next request is stored on the session row as pick_queued, so the chip can show it as
  # pending while the turn runs; the mark ends with the turn (idle or complete) or when the edge sends it cleared.
  use ExUnit.Case, async: true
  alias Polianka.Projection

  defp ev(type, payload) do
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
    }
  end

  defp spawned do
    Projection.new()
    |> Projection.apply(ev("topic.hello", %{"topic" => %{"id" => "t_1", "name" => "t"}, "gen" => 1}))
    |> Projection.apply(
      ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w", "status" => "working"}})
    )
  end

  defp row(st), do: st |> Projection.rows("sessions") |> Enum.find(&(&1["id"] == "s_1"))

  test "a parked pick is stored on the row while the turn runs" do
    st = Projection.apply(spawned(), ev("session.status", %{"pick_queued" => true}))
    assert row(st)["pick_queued"] == true
    assert row(st)["status"] == "working"
  end

  test "a status update that only moves the detail keeps the parked mark" do
    st =
      spawned()
      |> Projection.apply(ev("session.status", %{"pick_queued" => true}))
      |> Projection.apply(ev("session.status", %{"status_detail" => "running a tool"}))

    assert row(st)["pick_queued"] == true
  end

  test "the mark stays while the session is working and ends with the turn" do
    st =
      spawned()
      |> Projection.apply(ev("session.status", %{"pick_queued" => true, "status" => "working"}))

    assert row(st)["pick_queued"] == true

    st = Projection.apply(st, ev("session.status", %{"status" => "idle", "status_detail" => nil}))
    assert row(st)["pick_queued"] == nil
  end

  test "an explicit cleared mark drops it from the row" do
    st =
      spawned()
      |> Projection.apply(ev("session.status", %{"pick_queued" => true}))
      |> Projection.apply(ev("session.status", %{"pick_queued" => nil}))

    assert row(st)["pick_queued"] == nil
  end
end
