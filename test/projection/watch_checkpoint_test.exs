defmodule Polianka.WatchCheckpointTest do
  # a watch.registered re-announce (rename, owner change, topic pause) must not wipe the projected checkpoint,
  # and a topic pause must survive a restart (it rides in the checkpoint)
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Watches.Core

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

  @w %{
    "id" => "w1",
    "name" => "job",
    "owner" => "s_1",
    "state" => "armed",
    "spec" => %{"v" => 3, "check" => "squeue", "every" => 60},
    "created_at" => "2026-11-10T00:00:00.000Z"
  }

  defp row(st), do: st |> Projection.rows("watches") |> Enum.find(&(&1["id"] == "w1"))

  defp ckpt(r) do
    case r["checkpoint"] do
      c when is_binary(c) -> JSON.decode!(c)
      c -> c
    end
  end

  defp armed do
    Projection.new()
    |> Projection.apply(ev("watch.registered", @w))
    |> Projection.apply(
      ev("watch.event", %{
        "watch" => "w1",
        "kind" => "checkpoint",
        "state" => %{"at" => 5_000, "checks" => %{"count" => 7, "last_at" => 4_000, "next_at" => 9_000}}
      })
    )
  end

  test "a re-announce keeps the checkpoint" do
    st = armed()
    assert ckpt(row(st))["checks"]["count"] == 7

    st = Projection.apply(st, ev("watch.registered", Map.put(@w, "name", "renamed")))
    assert row(st)["name"] == "renamed"
    assert ckpt(row(st))["checks"]["count"] == 7
    assert row(st)["next_check_at"] == 9_000
  end

  test "a topic pause is stored with the checkpoint, restored by from_row and lifted on resume" do
    st = armed()
    paused = Map.merge(@w, %{"paused_by" => "topic_archived", "paused_at" => "2026-11-10T01:00:00.000Z"})
    st = Projection.apply(st, ev("watch.registered", paused))
    assert ckpt(row(st))["paused_by"] == "topic_archived"
    assert ckpt(row(st))["checks"]["count"] == 7

    w = Core.from_row(row(st), 20_000)
    assert w["paused_by"] == "topic_archived"
    assert w["checks"]["count"] == 7

    st = Projection.apply(st, ev("watch.registered", @w))
    refute Map.has_key?(ckpt(row(st)), "paused_by")
    refute Map.has_key?(Core.from_row(row(st), 20_000), "paused_by")
  end

  test "a later checkpoint of a paused watch keeps the pause" do
    st = armed()
    st = Projection.apply(st, ev("watch.registered", Map.put(@w, "paused_by", "topic_archived")))

    st =
      Projection.apply(
        st,
        ev("watch.event", %{
          "watch" => "w1",
          "kind" => "checkpoint",
          "state" => %{"at" => 6_000, "checks" => %{"count" => 8}}
        })
      )

    assert ckpt(row(st))["paused_by"] == "topic_archived"
    assert ckpt(row(st))["checks"]["count"] == 8
  end
end
