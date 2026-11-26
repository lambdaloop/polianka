defmodule Polianka.Core.ToolHandler.SlowEdgeIoTest do
  # The edge link is a single process. While it is slow (suspended here), a session's
  # edge call must not hold the tool handler: other sessions' tool calls keep being answered.
  # global :test_edge_core app env: not async
  use ExUnit.Case, async: false
  alias Polianka.Core.ToolHandler
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore

  @moduletag :tmp_dir
  @topic "tp_slow_edge"
  @root "s_root"

  setup %{tmp_dir: dir} do
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    core = :"edge_core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)
    Application.put_env(:polianka, :test_edge_core, core)
    on_exit(fn -> Application.delete_env(:polianka, :test_edge_core) end)
    at = "2024-11-20T00:00:00Z"
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "slow", "root_session" => @root, "host" => "h", "settings" => %{}}}}
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @topic, projection: Polianka.Projection.apply(Polianka.Projection.new(), hello))
    %{core: core, h: h}
  end

  # a link for `edge` that never answers the commands it is sent
  defp silent_link(core, edge) do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, _} = Core.register(edge, pid, core)
    pid
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")

  defp call(h, n, tool, args, extra) do
    frame = Map.merge(%{"t" => "tool_req", "req_id" => req(n), "tool" => tool, "args" => args, "session_id" => @root, "cwd" => "/w"}, extra)
    ToolHandler.handle(frame, server: h)
  end

  test "a spawn waiting on a slow edge link does not hold other sessions' tool calls", %{core: core, h: h} do
    silent_link(core, "ws2")
    :sys.suspend(core)
    try do
      parked = Task.async(fn -> call(h, 1, "hub_spawn", %{"task" => "train", "host" => "ws2"}, %{"edge" => "ws2"}) end)
      # give the first call time to reach the slow link
      Process.sleep(200)

      {us, r} = :timer.tc(fn -> call(h, 2, "hub_ask_cancel", %{"id" => "nope"}, %{"edge" => "ws1"}) end)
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
