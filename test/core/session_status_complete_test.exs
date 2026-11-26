defmodule Polianka.Core.SessionStatusCompleteTest do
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

  defp status(st), do: Enum.find(Projection.rows(st, "sessions"), &(&1["id"] == "s_1"))

  test "a turn-end idle after session.completed does not overwrite complete; board fields still land" do
    st =
      Projection.new()
      |> Projection.apply(
        ev("topic.hello", %{"topic" => %{"id" => "t_1", "name" => "t", "root_session" => "s_0", "host" => "ws1"}})
      )
      |> Projection.apply(
        ev("session.spawned", %{"session" => %{"id" => "s_1", "name" => "w", "parent" => "s_0", "host" => "ws1"}})
      )
      |> Projection.apply(ev("session.status", %{"status" => "working"}))
      |> Projection.apply(ev("session.completed", %{"outcome" => "done"}))
      |> Projection.apply(
        ev("session.status", %{
          "status" => "idle",
          "status_detail" => "turn ended",
          "autonomy_effective" => "hold",
          "waiting_on" => [%{"kind" => "job"}]
        })
      )

    s = status(st)
    assert s["status"] == "complete"
    assert s["status_detail"] == "done"
    assert s["autonomy_effective"] == "hold"
    # a reopen's working still moves it on
    assert status(Projection.apply(st, ev("session.status", %{"status" => "working"})))["status"] == "working"
  end
end
