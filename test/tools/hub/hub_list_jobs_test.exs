defmodule Polianka.Tools.Hub.HubListJobsTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection
  alias Polianka.Tools.Hub

  @topic "tp_jobs"
  @at "2024-11-20T00:00:00Z"

  defp ev(id, type, payload, node \\ nil),
    do: %{
      "id" => id,
      "seq" => 0,
      "rowid" => 0,
      "type" => type,
      "topic" => @topic,
      "node" => node,
      "ts" => @at,
      "received_at" => @at,
      "payload" => payload
    }

  defp proj do
    [
      ev("h", "topic.hello", %{
        "topic" => %{"id" => @topic, "name" => "jobs", "root_session" => "s_root", "host" => "h", "settings" => %{}}
      }),
      ev(
        "s1",
        "session.spawned",
        %{"session" => %{"id" => "s_kid", "name" => "kid", "parent" => "s_root", "topic" => @topic}},
        "s_kid"
      ),
      ev("j1", "subagent.updated", %{
        "node" => "s_root",
        "id" => "swarm:session_guppy_1795406454174_1b9e3daf47e517a5",
        "name" => "guppy",
        "task" => "double agent reply",
        "status" => "running"
      }),
      ev("j2", "subagent.updated", %{
        "node" => "s_root",
        "id" => "bg:abc",
        "kind" => "task",
        "name" => "sleep 60",
        "status" => "completed"
      }),
      ev("j3", "subagent.updated", %{
        "node" => "s_root",
        "id" => "swarm:session_owl_1_ab",
        "name" => "owl",
        "status" => "idle",
        "deleted" => true
      })
    ]
    |> Enum.reduce(Projection.new(), &Projection.apply(&2, &1))
  end

  test "hub_list shows each session's live jobs: running swarm workers, not finished or deleted rows" do
    ctx = %{proj: proj(), topic: @topic, session: "s_root"}
    assert %{"s_root" => [%{"name" => "guppy · double agent reply", "status" => "running"}]} = Hub.live_jobs(ctx)
    {:ok, r} = Hub.build("hub_list", %{"scope" => "all", "include_status_line" => true}, ctx) |> unwrap()
    assert r =~ "jobs: guppy · double agent reply (running)"
    refute r =~ "sleep 60"
    refute r =~ "owl"
  end

  test "a finished session's leftover running rows are not live jobs" do
    p =
      [
        ev("j4", "subagent.updated", %{
          "node" => "s_kid",
          "id" => "bg:old",
          "kind" => "task",
          "name" => "sleep 99",
          "status" => "running"
        }),
        ev("c1", "session.completed", %{"node" => "s_kid"}, "s_kid")
      ]
      |> Enum.reduce(proj(), &Projection.apply(&2, &1))

    status = Polianka.Projection.Db.get(p, "sessions", "s_kid")["status"]
    assert status in ["complete", "completed"]
    refute Map.has_key?(Hub.live_jobs(%{proj: p, topic: @topic, session: "s_root"}), "s_kid")
  end

  defp unwrap({:ok, _evs, text, _d}), do: {:ok, text}
  defp unwrap(%{"text" => t}), do: {:ok, t}
  defp unwrap(other), do: {:ok, inspect(other)}
end
