defmodule Polianka.DeclaredDoneTest do
  # a session says "my whole task is finished" (hub_status done: true); the flag lives until a new turn,
  # a message from Lili, or complete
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
    |> Projection.apply(ev("session.spawned", %{"session" => %{"id" => "s_1", "topic" => "t_1", "name" => "w"}}))
  end

  defp row(st), do: st |> Projection.rows("sessions") |> hd()
  defp done?(st), do: row(st)["declared_done_at"] not in [nil, ""]

  test "a session starts not declared done, hub_status done: true sets the flag with its time" do
    st = base()
    refute done?(st)

    st =
      Projection.apply(
        st,
        ev("session.status", %{"status_detail" => "finished", "declared_done" => true}, %{
          "received_at" => "2026-11-10T01:00:00.000Z"
        })
      )

    assert row(st)["declared_done_at"] == "2026-11-10T01:00:00.000Z"
  end

  test "ordinary status updates inside the turn keep the flag" do
    st =
      base()
      |> Projection.apply(ev("session.status", %{"declared_done" => true}))
      |> Projection.apply(ev("session.status", %{"status" => "working", "status_detail" => "hub_report"}))
      |> Projection.apply(ev("session.status", %{"status" => "idle", "status_detail" => "finished"}))

    assert done?(st)
  end

  test "a new turn (the turn-start status) clears it" do
    st =
      base()
      |> Projection.apply(ev("session.status", %{"declared_done" => true}))
      |> Projection.apply(
        ev("session.status", %{"status" => "working", "status_detail" => "thinking", "turn_start" => true})
      )

    refute done?(st)
  end

  test "done: false clears it" do
    st =
      base()
      |> Projection.apply(ev("session.status", %{"declared_done" => true}))
      |> Projection.apply(ev("session.status", %{"declared_done" => false}))

    refute done?(st)
  end

  test "a message from Lili clears it, a message from another session does not" do
    st = Projection.apply(base(), ev("session.status", %{"declared_done" => true}))
    st2 = Projection.apply(st, ev("input.received", %{"node" => "s_1", "actor" => "agent"}))
    assert done?(st2)
    st3 = Projection.apply(st, ev("input.received", %{"node" => "s_1", "actor" => "human"}))
    refute done?(st3)
  end

  test "complete clears it and a complete session cannot be declared done" do
    st =
      base()
      |> Projection.apply(ev("session.status", %{"declared_done" => true}))
      |> Projection.apply(ev("session.completed", %{"outcome" => "ok"}))

    assert row(st)["status"] == "complete"
    refute done?(st)
    st = Projection.apply(st, ev("session.status", %{"declared_done" => true}))
    refute done?(st)
  end
end
