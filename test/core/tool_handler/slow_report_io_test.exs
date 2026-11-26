defmodule Polianka.Core.ToolHandler.SlowReportIoTest do
  # A session's report.json sits on a slow disk. Reading it (done reports look for a hand-written
  # report.json) must not hold the shared tool handler: other sessions' calls keep being answered.
  # A named pipe stands in for the slow file: reading it blocks until a writer opens it.
  # global :test_edge_core app env: not async
  use ExUnit.Case, async: false
  alias Polianka.Core.ToolHandler
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore

  @moduletag :tmp_dir
  @topic "tp_slow_report"
  @root "s_root"

  setup %{tmp_dir: dir} do
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    core = :"edge_core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)
    Application.put_env(:polianka, :test_edge_core, core)
    on_exit(fn -> Application.delete_env(:polianka, :test_edge_core) end)
    at = "2024-11-20T00:00:00Z"
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "slowrep", "root_session" => @root, "host" => "ws1", "folder" => folder, "settings" => %{}}}}
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @topic, projection: Polianka.Projection.apply(Polianka.Projection.new(), hello))
    me = self()
    pid = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", pid, core)
    %{h: h, folder: folder}
  end

  defp fwd(me) do
    receive do
      {:edge_push, f} -> for g <- (case f do %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd")); g -> [g] end), do: send(me, {:pushed, g}); fwd(me)
      _ -> fwd(me)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")
  defp sid(n), do: "s_" <> String.downcase(req(n))

  defp call(h, n, tool, args, from) do
    ToolHandler.handle(%{"t" => "tool_req", "req_id" => req(n), "tool" => tool, "args" => args, "session_id" => from, "cwd" => "/w", "edge" => "ws1"}, server: h)
  end

  test "a slow report.json read does not hold other sessions' tool calls", %{h: h, folder: folder} do
    assert call(h, 1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = sid(1)

    scratch = Path.join(folder, "dev/sessions/kid")
    File.mkdir_p!(scratch)
    fifo = Path.join(scratch, "report.json")
    {_, 0} = System.cmd("mkfifo", [fifo])
    # a separate shell opens the pipe for writing after 3 s, which is when the slow read completes
    Task.start(fn -> System.cmd("sh", ["-c", "sleep 3; : > \"$1\"", "sh", fifo]) end)

    parked = Task.async(fn -> call(h, 2, "contact_parent", %{"reason" => "done", "message" => "built it"}, kid) end)
    # give the report read time to reach the slow file
    Process.sleep(300)

    {us, r} = :timer.tc(fn -> call(h, 3, "hub_ask_cancel", %{"id" => "nope"}, @root) end)
    IO.puts("[measure] unrelated tool call while a report.json read is slow: #{div(us, 1000)} ms")
    assert us < 2_000_000, "unrelated call waited #{div(us, 1000)} ms behind a slow report.json read"
    assert is_map(r)

    # the slow disk answers: an empty file is not a hand report, so the living report is used
    r2 = Task.await(parked, 10_000)
    assert r2["ok"], inspect(r2)
    assert File.read!(Path.join(scratch, "report.json")) =~ "\"schema\""
  end
end
