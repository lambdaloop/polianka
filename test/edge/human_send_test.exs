defmodule Polianka.Edge.HumanSendTest do
  use ExUnit.Case, async: false
  alias Polianka.EdgeLink.{Core, Client}
  alias Polianka.Edge.Runtime
  alias Polianka.Topic.HostAuth

  @moduletag :tmp_dir

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text) do
      send(:persistent_term.get({__MODULE__, :test}), {:fake, {:send_message, id, text}})
      :ok
    end

    def send_message(id, text, _opts), do: send_message(id, text)
    def note_human(_id, _text), do: :ok
    def info(_), do: %{status: :idle}
    def request(_, _), do: :ok
  end

  test "a human prompt over the link is acked at once and its input events reach core", %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    :persistent_term.put({FakeSession, :test}, self())
    Polianka.Config.put_test(:ext_hosts, %{"tokh" => "edgeh"})
    HostAuth.reload()

    on_exit(fn ->
      Polianka.Config.delete_test(:ext_hosts)
      HostAuth.reload()
    end)

    {:ok, store} =
      Polianka.EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: :off,
        disk_ms: :off,
        backup_hour: :off,
        lock_wait: 2_000
      )

    core = :"core_h_#{System.unique_integer([:positive])}"
    {:ok, _} = Core.start_link(name: core, store: store)

    {:ok, web} =
      Bandit.start_link(
        plug: {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000, tool_opts: []]},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(web)

    cl = :"cl_h_#{System.unique_integer([:positive])}"
    rt = :"rt_h_#{System.unique_integer([:positive])}"
    me = self()

    {:ok, _} =
      Runtime.start_link(
        name: rt,
        root: Path.join(dir, "rt"),
        edge: "edgeh",
        link: cl,
        start: fn o ->
          send(me, {:start, o})
          {:ok, self()}
        end,
        stop: fn _ -> :ok end,
        session: FakeSession
      )

    Polianka.TestLease.hold(rt, ["t1"])

    {:ok, pid} =
      Client.start_link(
        name: cl,
        url: "ws://127.0.0.1:#{port}/ws/edge",
        token: "tokh",
        edge: "edgeh",
        db: Path.join(dir, "edge.db"),
        ping_ms: 500,
        dead_ms: 8_000,
        command_handler: Runtime.handler(rt)
      )

    Process.unlink(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => "h1",
      "topic" => "t1",
      "role" => "worker",
      "name" => "w",
      "spawn" => %{"task" => "do", "done_when" => "d"}
    })

    assert_receive {:fake, {:send_message, "h1", _}}, 2000
    wait_up(core, 40)

    one = fn id, actor ->
      t0 = System.monotonic_time(:microsecond)

      {:ok, _} =
        Core.command(
          "edgeh",
          id,
          %{
            "op" => "rpc",
            "session" => "h1",
            "actor" => actor,
            "via" => "web",
            "id" => id,
            "rpc" => %{"type" => "prompt", "message" => "hello"}
          },
          60_000,
          core
        )

      r = await(core, id, 20_000)
      {(System.monotonic_time(:microsecond) - t0) / 1000, r}
    end

    for actor <- ["human", "agent"] do
      ms =
        for i <- 1..20 do
          {dt, r} = one.("c-#{actor}-#{i}", actor)
          assert %{"status" => "applied", "result" => %{"accepted" => true}} = r
          dt
        end
        |> Enum.sort()

      IO.puts(
        "#{actor} cmd core->edge applied ack: p50 #{Enum.at(ms, 10) |> Float.round(1)} ms p95 #{Enum.at(ms, 18) |> Float.round(1)} ms max #{List.last(ms) |> Float.round(1)} ms"
      )

      # was 5058 ms for every human prompt while the link loop and the runtime waited on each other
      assert Enum.at(ms, 18) < 500
    end
  end

  defp wait_up(_, 0), do: flunk("edge never connected")

  defp wait_up(core, n) do
    if Core.owner("h1", core) != nil or (is_map(Core.edges(core)) and map_size(Core.edges(core)) > 0),
      do: :ok,
      else:
        (
          Process.sleep(100)
          wait_up(core, n - 1)
        )
  end

  defp await(core, id, ms) do
    case Core.command_status(id, core) do
      %{"status" => s} = r when s in ["applied", "failed", "expired"] ->
        r

      _ ->
        if ms <= 0,
          do: :timeout,
          else:
            (
              Process.sleep(20)
              await(core, id, ms - 20)
            )
    end
  end
end
