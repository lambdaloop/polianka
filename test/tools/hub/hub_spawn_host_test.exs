defmodule Polianka.Tools.Hub.HubSpawnHostTest do
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  # these tests are about where a started session runs: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.EdgeLink.Core
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_host"
  @root "s_root"

  setup %{tmp_dir: dir} do
    host = ToolHost.boot(dir, edge: nil)
    ToolHost.topic(@topic, @root, name: "host")
    %{core: host.core, h: @topic}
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
      {:edge_push, f} ->
        for g <-
              (case f do
                 %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd"))
                 g -> [g]
               end),
            do: send(me, {:pushed, edge, g})

        fwd(me, edge)

      _ ->
        fwd(me, edge)
    end
  end

  defp req(n), do: "01JD5Z8K7Q" <> String.pad_leading(Integer.to_string(n), 16, "0")

  defp spawn_call(h, n, args, extra \\ %{}) do
    ToolHost.call(h, n, "hub_spawn", args, Map.get(extra, "session_id", @root), Map.delete(extra, "session_id"))
  end

  test "host routes the spawn command to that edge's link", %{core: core, h: h} do
    link(core, "ws1")
    link(core, "ws2")
    r = spawn_call(h, 1, %{"task" => "train", "host" => "ws2"}, %{"edge" => "ws1"})
    assert r["ok"], inspect(r)
    sid = "s_" <> String.downcase(req(1))

    assert_receive {:pushed, "ws2",
                    %{"t" => "cmd", "id" => "spawn:" <> ^sid, "cmd" => %{"op" => "spawn", "session" => ^sid}}}

    refute_received {:pushed, "ws1", _}
  end

  test "default host is the caller's own edge", %{core: core, h: h} do
    link(core, "ws1")
    link(core, "ws2")
    assert spawn_call(h, 2, %{"task" => "x"}, %{"edge" => "ws1"})["ok"]
    assert_receive {:pushed, "ws1", %{"t" => "cmd", "cmd" => %{"op" => "spawn"}}}
    refute_received {:pushed, "ws2", _}
  end

  test "Polianka.Tools sets the frame edge from ctx.edge, and core routes the spawn to it", %{core: core} do
    link(core, "ws1")
    link(core, "ws2")
    me = self()

    ctx = %{
      session_id: @root,
      topic: @topic,
      edge: "ws2",
      outbox: fn _ -> :ok end,
      new_id: fn -> req(5) end,
      core: fn f, _t ->
        send(me, {:frame, f})

        r =
          ToolHost.handle(f |> Map.put("topic", @topic) |> Map.put("actor", "human") |> Map.put("start_card", true),
            edge: nil
          )

        if r["ok"], do: {:ok, r["details"]}, else: {:error, r["error"] || r["text"]}
      end
    }

    assert {:ok, _} = Polianka.Tools.call(ctx, "hub_spawn", %{"task" => "x", "name" => "n", "start" => true})
    assert_receive {:frame, %{"edge" => "ws2"}}
    assert_receive {:pushed, "ws2", %{"t" => "cmd", "cmd" => %{"op" => "spawn"}}}
    refute_received {:pushed, "ws1", _}
  end

  test "handle edge: (link identity) overrides the frame's edge", %{core: core, h: h} do
    link(core, "ws1")
    link(core, "ws2")
    frame = ToolHost.frame(6, "hub_spawn", %{"task" => "x"}, @root, h, %{"edge" => "ws1"})
    assert ToolHost.handle(frame, edge: "ws2")["ok"]
    assert_receive {:pushed, "ws2", %{"t" => "cmd", "cmd" => %{"op" => "spawn"}}}
    refute_received {:pushed, "ws1", _}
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

  test "a child session may not hub_spawn; a human-started turn or the root may", %{core: core, h: h} do
    link(core, "ws1")
    r = spawn_call(h, 7, %{"task" => "x"}, %{"session_id" => "s_kid", "edge" => "ws1", "actor" => "agent"})
    refute r["ok"]
    msg = r["error"] || r["text"]
    assert msg =~ "manager only" and msg =~ "subagents" and msg =~ "swarm"
    refute_received {:pushed, "ws1", _}
    assert spawn_call(h, 8, %{"task" => "x"}, %{"session_id" => "s_kid", "edge" => "ws1", "actor" => "human"})["ok"]
  end

  defp until(f, n \\ 100) do
    cond do
      f.() ->
        :ok

      n == 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(20)
        until(f, n - 1)
    end
  end
end
