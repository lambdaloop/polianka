defmodule Polianka.Contract.DeliveryEdgeTest do
  @moduledoc """
  Delivery contracts over the real link: the same expectations as C1 (once) and the resend rules, entered
  through core -> /ws/edge -> Edge.Runtime instead of calling the session directly. The session end is a
  recording stand-in, so what is pinned is the hand-off: one send per command id, a resend of the same
  command answered from the edge's record, and a retry attempt (key `id~2`) reaching the session under the
  hub command id so the session's own duplicate check (J6) can see it.
  """
  use ExUnit.Case, async: false
  @moduletag :contract
  @moduletag :tmp_dir

  alias Polianka.Edge.Runtime
  alias Polianka.EdgeLink.{Client, Core}
  alias Polianka.Topic.HostAuth

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text, opts \\ []) do
      send(:persistent_term.get({__MODULE__, :test}), {:fake, {:send_message, id, text, opts[:cmd_id]}})
      :ok
    end

    def note_human(_id, _text), do: :ok
    def info(_), do: %{status: :idle}
    def request(_, _), do: :ok
  end

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    :persistent_term.put({FakeSession, :test}, self())
    Polianka.Config.put_test(:ext_hosts, %{"tokc" => "edgec"})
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

    core = :edge_ct_core
    start_supervised!(spec(:core, Core, name: core, store: store))

    {:ok, web} =
      Bandit.start_link(
        plug: {PoliankaWeb.EdgeSocket, [core: core, idle_ms: 5_000, tool_opts: []]},
        port: 0,
        ip: :loopback,
        startup_log: false
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    cl = :edge_ct_cl
    rt = :edge_ct_rt
    me = self()

    start_supervised!(
      spec(
        :rt,
        Runtime,
        name: rt,
        root: Path.join(dir, "rt"),
        edge: "edgec",
        link: cl,
        start: fn o ->
          send(me, {:start, o})
          {:ok, self()}
        end,
        stop: fn _ -> :ok end,
        session: FakeSession
      )
    )

    Polianka.TestLease.hold(rt, ["t1"])

    start_supervised!(
      spec(
        :cl,
        Client,
        name: cl,
        url: "ws://127.0.0.1:#{port}/ws/edge",
        token: "tokc",
        edge: "edgec",
        db: Path.join(dir, "edge.db"),
        ping_ms: 500,
        dead_ms: 8_000,
        command_handler: Runtime.handler(rt)
      )
    )

    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => "c1",
      "topic" => "t1",
      "role" => "worker",
      "name" => "w",
      "spawn" => %{"task" => "do", "done_when" => "d"}
    })

    assert_receive {:fake, {:send_message, "c1", _, _}}, 2000
    wait_up(core, 40)
    %{core: core}
  end

  defp spec(id, mod, opts), do: %{id: id, start: {mod, :start_link, [opts]}}

  # one hub command as the topic sends it: `key` is the core queue key, `cmd_id` the hub command id
  defp send_cmd(core, key, cmd_id, text) do
    frame = %{
      "op" => "rpc",
      "session" => "c1",
      "actor" => "human",
      "via" => "web",
      "id" => cmd_id,
      "cmd_id" => cmd_id,
      "rpc" => %{"type" => "prompt", "message" => text}
    }

    {:ok, _} = Core.command("edgec", key, frame, 60_000, core)
    await(core, key, 20_000)
  end

  test "E1 a message sent over the link reaches the session once and is acked applied", %{core: core} do
    assert %{"status" => "applied", "result" => %{"accepted" => true}} = send_cmd(core, "topic:m1", "m1", "hello once")
    assert_receive {:fake, {:send_message, "c1", text, "m1"}}, 2000
    assert text =~ "hello once"
    refute_receive {:fake, {:send_message, "c1", _, _}}, 300
  end

  test "E2 the same command sent again over the link is answered from the record, not sent twice", %{core: core} do
    assert %{"status" => "applied"} = send_cmd(core, "topic:m2", "m2", "again")
    assert_receive {:fake, {:send_message, "c1", _, "m2"}}, 2000
    assert %{"status" => "applied"} = send_cmd(core, "topic:m2", "m2", "again")
    refute_receive {:fake, {:send_message, "c1", _, _}}, 300
  end

  test "E3 a retry attempt is a new link command that still carries the hub command id", %{core: core} do
    assert %{"status" => "applied"} = send_cmd(core, "topic:m3", "m3", "retry me")
    assert_receive {:fake, {:send_message, "c1", _, "m3"}}, 2000
    assert %{"status" => "applied"} = send_cmd(core, "topic:m3~2", "m3", "retry me")
    # the session sees the same id again, so its own duplicate check decides, not a fresh id
    assert_receive {:fake, {:send_message, "c1", _, "m3"}}, 2000
  end

  defp wait_up(_, 0), do: flunk("edge never connected")

  defp wait_up(core, n) do
    if is_map(Core.edges(core)) and map_size(Core.edges(core)) > 0,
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
