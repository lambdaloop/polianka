defmodule Polianka.TopicNode.ReleaseStatusTest do
  use ExUnit.Case, async: false

  alias Polianka.TopicNode.ReleaseStatus

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    topics = Path.join(tmp, "topics")
    File.mkdir_p!(topics)

    %{
      topics: topics,
      tmp: tmp,
      current: release(tmp, "cur11111aaaa"),
      old: release(tmp, "old22222bbbb"),
      new: release(tmp, "new33333cccc")
    }
  end

  test "a node pinned on the hub release reads current", ctx do
    node!(ctx.topics, "t1", %{"release" => ctx.current})

    assert %{current: "cur11111", nodes: [%{topic: "t1", release: "cur11111", state: "current"}]} =
             ReleaseStatus.report(ctx.topics, ctx.current)
  end

  test "a node on an older release with a reload waiting shows the follow state and reason", ctx do
    follow = %{
      from: ctx.old,
      to: ctx.new,
      state: "pending",
      reason: "waiting: 1 live session(s)",
      since: "2026-12-08T17:00:00Z"
    }

    node!(ctx.topics, "t2", %{"release" => ctx.old, "follow.json" => JSON.encode!(follow)})
    report = ReleaseStatus.report(ctx.topics, ctx.current)

    assert [
             %{
               topic: "t2",
               release: "old22222",
               state: "pending",
               to: "new33333",
               reason: "waiting: 1 live session(s)",
               since: "2026-12-08T17:00:00Z"
             }
           ] = report.nodes

    assert ReleaseStatus.warnings(report) == []
  end

  test "a follow that rolled back is a warning naming the node and its old release", ctx do
    follow = %{from: ctx.old, to: ctx.new, state: "rolled_back", reason: "start failed", since: "t"}
    node!(ctx.topics, "t3", %{"release" => ctx.old, "follow.json" => JSON.encode!(follow)})

    assert [%{topic: "t3", warning: warning}] = ReleaseStatus.warnings(ReleaseStatus.report(ctx.topics, ctx.current))
    assert warning == "topic node t3 stayed on old22222: follow to new33333 rolled_back: start failed"
  end

  test "a follow being retried is a warning too, until it gives up", ctx do
    follow = %{from: ctx.old, to: ctx.new, state: "retrying", reason: "start failed; attempt 1 of 5 failed", since: "t"}
    node!(ctx.topics, "t4", %{"release" => ctx.old, "follow.json" => JSON.encode!(follow)})

    assert [%{topic: "t4", warning: warning}] = ReleaseStatus.warnings(ReleaseStatus.report(ctx.topics, ctx.current))

    assert warning ==
             "topic node t4 stayed on old22222: follow to new33333 retrying: start failed; attempt 1 of 5 failed"
  end

  test "a node with an empty release marker reads unknown, and a dir with no marker is not a node", ctx do
    node!(ctx.topics, "t4", %{"release" => ""})
    node!(ctx.topics, "stray", %{"node.log" => "x"})

    assert [%{topic: "t4", release: nil, state: "unknown"}] = ReleaseStatus.report(ctx.topics, ctx.current).nodes
  end

  test "a missing topics dir reads no nodes and still names the hub release", ctx do
    assert %{current: "cur11111", nodes: []} = ReleaseStatus.report(Path.join(ctx.tmp, "nope"), ctx.current)
  end

  test "current_dir follows var/releases/current under POLIANKA_ROOT", ctx do
    File.mkdir_p!(Path.join(ctx.tmp, "var/releases"))
    File.ln_s!(ctx.current, Path.join(ctx.tmp, "var/releases/current"))
    System.put_env("POLIANKA_ROOT", ctx.tmp)
    on_exit(fn -> System.delete_env("POLIANKA_ROOT") end)

    assert ReleaseStatus.current_dir() == ctx.current
  end

  defp release(tmp, sha) do
    dir = Path.join([tmp, "releases", sha])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, ".commit"), sha <> "\n")
    dir
  end

  defp node!(topics, id, files) do
    dir = Path.join(topics, id)
    File.mkdir_p!(dir)
    for {name, text} <- files, do: File.write!(Path.join(dir, name), text)
  end
end
