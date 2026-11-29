defmodule Polianka.Edge.InflightUndoTest do
  @moduledoc "The fast lane's in-flight counter does not leak when a command never reaches a live topic edge."
  use ExUnit.Case, async: true
  alias Polianka.Edge.{Router, Runtime, TopicEdge}
  alias Polianka.Edge.Runtime.{Cmd, Mirror}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"inflight_undo_#{System.unique_integer([:positive])}"
    opts = [name: name, root: dir, edge: "e1", boot: false, hosts: false, watch_rows: false, root_watch_ms: 0]
    start_supervised!({Runtime, opts}, id: name)
    {:ok, rt: name, tab: Mirror.mirror_table(Router.inst(name))}
  end

  test "a command whose edge dies with it queued leaves the counter at zero", %{rt: rt, tab: tab} do
    topic = "iu-#{System.unique_integer([:positive])}"
    assert {:ok, _} = TopicEdge.run_in(rt, topic, fn -> :up end)
    pid = TopicEdge.whereis(rt, topic)
    :sys.suspend(pid)

    cmd = %{"op" => "noop", "topic" => topic}
    task = Task.async(fn -> catch_exit(Cmd.call_cmd(rt, cmd)) end)

    assert Polianka.TestWait.until(fn -> Mirror.inflight_count(tab, {:any, topic}) == 1 end, 5_000)
    Process.exit(pid, :kill)
    assert {:killed, _} = Task.await(task, 10_000)
    assert Mirror.inflight_count(tab, {:any, topic}) == 0
  end
end
