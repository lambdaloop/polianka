defmodule Polianka.Core.ToolHandler.HubSpawnHostTest do
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  alias Polianka.Core.ToolHandler
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore

  @moduletag :tmp_dir
  @topic "tp_host"
  @root "s_root"

  setup %{tmp_dir: dir} do
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil, lock_wait: 2_000)
    core = :"edge_core_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)
    Application.put_env(:polianka, :edge_core, core)
    on_exit(fn -> Application.delete_env(:polianka, :edge_core) end)
    at = "2024-11-20T00:00:00Z"
    hello = %{"id" => "hello", "seq" => 0, "rowid" => 0, "type" => "topic.hello", "topic" => @topic, "ts" => at, "received_at" => at,
              "payload" => %{"topic" => %{"id" => @topic, "name" => "host", "root_session" => @root, "host" => "h", "settings" => %{}}}}
    {:ok, h} = ToolHandler.start_link(name: nil, store: store, topic: @topic, projection: Polianka.Projection.apply(Polianka.Projection.new(), hello))
    %{core: core, h: h}
  end

  # a fake link connection for `edge`: registers and forwards every push to the test
  defp link(core, edge) do
    me = self()
    pid = spawn(fn -> fwd(me, edge) end)
    {:ok, _} = Core.register(edge, pid, core)
    pid
  end

  defp fwd(me, edge) do
    receive do
      {:edge_push, f} -> send(me, {:pushed, edge, f}); fwd(me, edge)
      _ -> fwd(me, edge)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")

  defp spawn_call(h, n, args, extra \\ %{}) do
    frame = Map.merge(%{"t" => "tool_req", "req_id" => req(n), "tool" => "hub_spawn", "args" => args, "session_id" => @root, "cwd" => "/w"}, extra)
    ToolHandler.handle(frame, server: h)
  end

  test "host routes the spawn command to that edge's link", %{core: core, h: h} do
    link(core, "ws1")
    link(core, "ws2")
    r = spawn_call(h, 1, %{"task" => "train", "host" => "ws2"}, %{"edge" => "ws1"})
    assert r["ok"], inspect(r)
    sid = "s_" <> String.downcase(req(1))
    assert_receive {:pushed, "ws2", %{"t" => "cmd", "id" => "spawn:" <> ^sid, "cmd" => %{"op" => "spawn", "session" => ^sid}}}
    refute_received {:pushed, "ws1", _}
  end

  test "default host is the caller's own edge", %{core: core, h: h} do
    link(core, "ws1")
    link(core, "ws2")
    assert spawn_call(h, 2, %{"task" => "x"}, %{"edge" => "ws1"})["ok"]
    assert_receive {:pushed, "ws1", %{"t" => "cmd", "cmd" => %{"op" => "spawn"}}}
    refute_received {:pushed, "ws2", _}
  end

  test "an offline host errors with since", %{core: core, h: h} do
    pid = link(core, "ws2")
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    until(fn -> match?(%{"ws2" => %{up: false}}, Core.edges(core)) end)
    %{"ws2" => %{since: t}} = Core.edges(core)
    r = spawn_call(h, 3, %{"task" => "x", "host" => "ws2"})
    refute r["ok"]
    iso = t |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    assert (r["error"] || r["text"]) =~ "host ws2 is offline since #{iso}"

    r = spawn_call(h, 4, %{"task" => "x", "host" => "nowhere"})
    assert (r["error"] || r["text"]) =~ "host nowhere is offline since never"
  end

  defp until(f, n \\ 100) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("condition not met")
      true -> Process.sleep(20); until(f, n - 1)
    end
  end
end
