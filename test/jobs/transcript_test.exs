defmodule Polianka.Jobs.TranscriptTest do
  use ExUnit.Case, async: true
  alias Polianka.Jobs
  alias Polianka.Jobs.Transcript
  alias Polianka.Root.EdgeCmds

  defp home do
    h = Path.join(System.tmp_dir!(), "subpull-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(h, "sessions"))
    File.mkdir_p!(Path.join([h, "state", "swarm"]))
    on_exit(fn -> File.rm_rf(h) end)
    h
  end

  defp msg(id, role, content, extra \\ %{}),
    do:
      Map.merge(
        %{"id" => id, "role" => role, "content" => content, "timestamp" => "2026-01-01T00:00:0#{String.last(id)}Z"},
        extra
      )

  defp text(t), do: %{"type" => "text", "text" => t}

  defp write_member(h, sid) do
    File.write!(
      Path.join([h, "sessions", sid <> ".json"]),
      JSON.encode!(%{
        "id" => sid,
        "messages" => [
          msg("m1", "user", [text("<system-reminder>ctx</system-reminder>")], %{"display_role" => "system"}),
          msg("m2", "user", [text("fix the parser")])
        ]
      })
    )

    File.write!(
      Path.join([h, "sessions", sid <> ".journal.jsonl"]),
      Enum.map_join(
        [
          %{
            "meta" => %{},
            "append_messages" => [
              msg("m3", "assistant", [
                text("on it"),
                %{"type" => "tool_use", "id" => "t", "name" => "bash", "input" => %{"command" => "ls"}}
              ])
            ]
          },
          %{"meta" => %{}},
          %{
            "meta" => %{},
            "append_messages" => [
              msg("m4", "user", [%{"type" => "tool_result", "tool_use_id" => "t", "content" => "a.ex"}])
            ]
          },
          %{
            "meta" => %{},
            "append_messages" => [
              msg("m5", "assistant", [
                %{
                  "type" => "tool_use",
                  "id" => "u",
                  "name" => "swarm",
                  "input" => %{"action" => "message", "message" => "parser fixed"}
                }
              ])
            ]
          }
        ],
        "\n",
        &JSON.encode!/1
      )
    )
  end

  test "messages merge the snapshot and journal; entries and parent traffic" do
    h = home()
    write_member(h, "session_a_1")
    ms = Transcript.messages(h, "session_a_1")
    assert Enum.map(ms, & &1["id"]) == ~w(m1 m2 m3 m4 m5)
    assert Transcript.messages(h, "../etc") == []
    [_, _, e3, e4, _] = Transcript.entries(ms)
    assert %{"text" => "on it", "tools" => [%{"name" => "bash", "input" => ~s({"command":"ls"})}]} = e3
    assert %{"results" => [%{"text" => "a.ex"}]} = e4

    assert [
             %{"dir" => "from_parent", "text" => "fix the parser", "entry_id" => "m2"},
             %{"dir" => "to_parent", "text" => "parser fixed"}
           ] =
             Transcript.parent_messages(ms)
  end

  test "tracker emits subagent.message once and serves subagent_pull for its own members only" do
    h = home()
    write_member(h, "session_a_1")
    # the member is loaded by the live daemon (an unloaded, never-seen member is old history, not a job)
    File.mkdir_p!(Path.join(h, "active_pids"))
    File.write!(Path.join([h, "active_pids", "session_a_1"]), System.pid())

    File.write!(
      Path.join([h, "state", "swarm", "s.json"]),
      JSON.encode!(%{
        "updated_at_unix_ms" => 1,
        "members" => [
          %{
            "session_id" => "session_a_1",
            "report_back_to_session_id" => "owner",
            "status" => "running",
            "task_label" => "parser"
          }
        ]
      })
    )

    me = self()

    {:ok, j} =
      Jobs.start_link(
        node: "owner",
        jcode_home: h,
        tmpdir: h,
        resync_ms: 3_600_000,
        tail_ms: 3_600_000,
        env: %{},
        emit: fn t, n, p, _ -> send(me, {:emit, t, n, p}) end
      )

    Jobs.resync(j)

    assert_receive {:emit, "subagent.message", "owner",
                    %{"subagent" => "swarm:session_a_1", "dir" => "from_parent", "entry_id" => "m2"}}

    assert_receive {:emit, "subagent.message", "owner", %{"dir" => "to_parent", "text" => "parser fixed"}}
    Jobs.resync(j)
    refute_receive {:emit, "subagent.message", _, _}, 50

    assert {:ok, %{"kind" => "agent", "entries" => es, "leaf_id" => "m5", "more" => false}} =
             Jobs.pull(j, "swarm:session_a_1")

    assert length(es) == 5
    assert {:ok, %{"entries" => [%{"id" => "m5"}]}} = Jobs.pull(j, "swarm:session_a_1", since: "m4")
    assert {:error, :no_such_subagent} = Jobs.pull(j, "swarm:other")

    ctx = %{session: %{"id" => "owner"}, subagent_pull: fn "owner", id, o -> Jobs.pull(j, id, o) end}

    assert {:ok, %{"kind" => "agent"}} =
             EdgeCmds.handle("subagent_pull", %{"args" => %{"subagent" => "swarm:session_a_1"}}, ctx)

    assert {:error, "no_such_node: " <> _} =
             EdgeCmds.handle("subagent_pull", %{"args" => %{"subagent" => "swarm:x"}}, ctx)

    assert {:error, "node and subagent required"} = EdgeCmds.handle("subagent_pull", %{"args" => %{}}, ctx)
  end

  test "B158: message tracking of vanished swarm members is kept until it grows past the cap, then dropped" do
    st = %{
      msg_seen: %{"a" => 1, "b" => 2},
      msg_sent: MapSet.new([{"swarm:a", "m1"}, {"swarm:b", "m1"}, {"swarm:b", "m2"}])
    }

    # a row that returns does not emit its old messages again
    assert Jobs.forget_gone(st, [%{"id" => "a"}]) == st

    out = Jobs.forget_gone(st, [%{"id" => "a"}], 3)
    assert out.msg_seen == %{"a" => 1}
    assert MapSet.to_list(out.msg_sent) == [{"swarm:a", "m1"}]
  end
end
