defmodule Polianka.Tools.Hub.SlowToolTimeoutTest do
  # Item 14: a tool that outlives its call deadline returns a timeout error frame (it does not
  # crash the caller), its slow work runs in a task under Polianka.Tasks, and the topic keeps
  # answering other calls. A suspended edge link stands in for the slow work.
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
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

  test "a slow tool returns a timeout error frame while the topic still answers", %{core: core} do
    silent_link(core, "ws2")
    :sys.suspend(core)
    Polianka.Counters.reset()

    try do
      log =
        capture_log(fn ->
          frame =
            ToolHost.frame(1, "hub_spawn", %{"task" => "train", "host" => "ws2"}, @root, @topic, %{"edge" => "ws2"})

          res = ToolHost.handle(frame, timeout: 400)
          assert res["ok"] == false
          assert res["retry"] == true
          assert res["text"] =~ "timed out after 400 ms"
        end)

      assert log =~ "timed out after 400 ms"
      assert Polianka.Counters.count(:tool_timeout) == 1

      # the topic did not wedge: a ping and an unrelated call answer at once
      assert %{} = ToolHost.projection(@topic)
      {us, r} = :timer.tc(fn -> call(2, "hub_ask_cancel", %{"id" => "nope"}, %{"edge" => "ws1"}) end)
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

    assert bad == [],
           "GenServer.call without a timeout (add one, or :infinity with a comment): " <> Enum.join(bad, ", ")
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
