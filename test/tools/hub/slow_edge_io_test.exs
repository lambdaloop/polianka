defmodule Polianka.Tools.Hub.SlowEdgeIoTest do
  # The edge link is a single process. While it is slow (suspended here), a session's
  # edge call must not hold the topic server: other sessions' tool calls keep being answered.
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.EdgeLink.Core
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_slow_edge"
  @root "s_root"

  setup %{tmp_dir: dir} do
    host = ToolHost.boot(dir)
    ToolHost.topic(@topic, @root, name: "slow")
    %{core: host.core}
  end

  # a link for `edge` that never answers the commands it is sent
  defp silent_link(core, edge) do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, _} = Core.register(edge, pid, core)
    pid
  end

  defp call(n, tool, args, extra), do: ToolHost.call(@topic, n, tool, args, @root, extra)

  test "a spawn waiting on a slow edge link does not hold other sessions' tool calls", %{core: core} do
    silent_link(core, "ws2")
    :sys.suspend(core)

    try do
      parked = Task.async(fn -> call(1, "hub_spawn", %{"task" => "train", "host" => "ws2"}, %{"edge" => "ws2"}) end)
      # give the first call time to reach the slow link
      Process.sleep(200)

      {us, r} = :timer.tc(fn -> call(2, "hub_ask_cancel", %{"id" => "nope"}, %{"edge" => "ws1"}) end)
      IO.puts("[measure] unrelated tool call while the edge link is slow: #{div(us, 1000)} ms")
      assert us < 2_000_000, "unrelated call waited #{div(us, 1000)} ms behind the slow edge link"
      assert is_map(r)
      assert Task.yield(parked, 0) == nil
      Task.shutdown(parked, :brutal_kill)
    after
      :sys.resume(core)
    end
  end
end
