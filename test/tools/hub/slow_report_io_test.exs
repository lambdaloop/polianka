defmodule Polianka.Tools.Hub.SlowReportIoTest do
  # A session's report.json sits on a slow disk. Reading it (done reports look for a hand-written
  # report.json) must not hold the topic server: other sessions' calls keep being answered.
  # A named pipe stands in for the slow file: reading it blocks until a writer opens it.
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_slow_report"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    folder = Path.join(dir, "repo")
    File.mkdir_p!(folder)
    ToolHost.topic(@topic, @root, name: "slowrep", host: "ws1", folder: folder)
    %{folder: folder}
  end

  defp sid(n), do: "s_" <> String.downcase(ToolHost.req(n))
  defp call(n, tool, args, from), do: ToolHost.call(@topic, n, tool, args, from)

  test "a slow report.json read does not hold other sessions' tool calls", %{folder: folder} do
    assert call(1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    kid = sid(1)

    scratch = Path.join(folder, "dev/sessions/kid")
    File.mkdir_p!(scratch)
    fifo = Path.join(scratch, "report.json")
    {_, 0} = System.cmd("mkfifo", [fifo], env: [])
    # a separate shell opens the pipe for writing after 3 s, which is when the slow read completes
    Task.start(fn -> System.cmd("sh", ["-c", "sleep 3; : > \"$1\"", "sh", fifo], env: []) end)

    parked = Task.async(fn -> call(2, "contact_parent", %{"reason" => "done", "message" => "built it"}, kid) end)
    # give the report read time to reach the slow file
    Process.sleep(300)

    {us, r} = :timer.tc(fn -> call(3, "hub_ask_cancel", %{"id" => "nope"}, @root) end)
    IO.puts("[measure] unrelated tool call while a report.json read is slow: #{div(us, 1000)} ms")
    assert us < 2_000_000, "unrelated call waited #{div(us, 1000)} ms behind a slow report.json read"
    assert is_map(r)

    # the slow disk answers: an empty file is not a hand report, so the living report is used
    r2 = Task.await(parked, 10_000)
    assert r2["ok"], inspect(r2)
    assert File.read!(Path.join(scratch, "report.json")) =~ "\"schema\""
  end
end
