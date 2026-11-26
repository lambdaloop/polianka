defmodule Polianka.Core.ToolHandler.SlowToolTimeoutTest do
  # Item 14: a tool that outlives its call deadline returns a timeout error frame (it does not
  # crash the caller), its slow work runs in a task under Polianka.Tasks, and the handler keeps
  # answering other calls. A suspended edge link stands in for the slow work.
  # global :test_edge_core app env: not async
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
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

  test "a slow tool returns a timeout error frame while the handler still answers", %{core: core, h: h} do
    silent_link(core, "ws2")
    :sys.suspend(core)
    Polianka.Counters.reset()

    try do
      log =
        capture_log(fn ->
          frame = %{"t" => "tool_req", "req_id" => req(1), "tool" => "hub_spawn", "args" => %{"task" => "train", "host" => "ws2"}, "session_id" => @root, "cwd" => "/w", "edge" => "ws2"}
          res = ToolHandler.handle(frame, server: h, timeout: 400)
          assert res["ok"] == false
          assert res["retry"] == true
          assert res["text"] =~ "timed out after 400 ms"
        end)

      assert log =~ "timed out after 400 ms"
      assert Polianka.Counters.count(:tool_timeout) == 1

      # the handler did not wedge: a ping and an unrelated call answer at once
      assert %{} = ToolHandler.projection(h)
      {us, r} = :timer.tc(fn -> call(h, 2, "hub_ask_cancel", %{"id" => "nope"}, %{"edge" => "ws1"}) end)
      assert us < 1_000_000
      assert is_map(r)
    after
      :sys.resume(core)
    end
  end

  test "every GenServer.call in lib has an explicit timeout" do
    files = Path.wildcard(Path.expand("../../../lib/**/*.ex", __DIR__))
    assert files != []

    bad =
      for f <- files,
          {:ok, ast} = Code.string_to_quoted(File.read!(f), file: f),
          line <- implicit_calls(ast),
          do: "#{Path.relative_to(f, Path.expand("../../..", __DIR__))}:#{line}"

    assert bad == [], "GenServer.call without a timeout (add one, or :infinity with a comment): " <> Enum.join(bad, ", ")
  end

  # lines of GenServer.call calls with no timeout: 2 args, or 1 when piped into
  defp implicit_calls(ast) do
    {_, acc} =
      Macro.prewalk(ast, %{piped: MapSet.new(), bad: []}, fn
        {:|>, _, [_, {{:., _, [{:__aliases__, _, [:GenServer]}, :call]}, meta, args}]} = n, acc ->
          acc = %{acc | piped: MapSet.put(acc.piped, meta)}
          {n, if(length(args) == 1, do: %{acc | bad: [meta[:line] | acc.bad]}, else: acc)}

        {{:., _, [{:__aliases__, _, [:GenServer]}, :call]}, meta, [_, _]} = n, acc ->
          {n, if(MapSet.member?(acc.piped, meta), do: acc, else: %{acc | bad: [meta[:line] | acc.bad]})}

        n, acc ->
          {n, acc}
      end)

    acc.bad
  end
end
