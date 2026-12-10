defmodule Polianka.DeclaredDoneTest do
  # sessions no longer declare themselves done: only Lili completes a session. An old event that carried
  # the flag (from before the change, replayed) leaves no mark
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

  test "an old declared-done status leaves no flag and the status still applies" do
    st =
      Projection.apply(
        base(),
        ev("session.status", %{"status_detail" => "finished", "declared_done" => true}, %{
          "received_at" => "2026-11-10T01:00:00.000Z"
        })
      )

    refute done?(st)
    assert row(st)["status_detail"] == "finished"
  end

  test "complete stays Lili's: it completes the session whatever an old flag said" do
    st =
      base()
      |> Projection.apply(ev("session.status", %{"declared_done" => true}))
      |> Projection.apply(ev("session.completed", %{"outcome" => "ok"}))

    assert row(st)["status"] == "complete"
    refute done?(st)
  end
end
