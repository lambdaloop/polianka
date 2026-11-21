defmodule Polianka.E2E.PiTopicTest do
  @moduledoc """
  pi topic end to end (spec §5.2): the edge launches the Node pi host
  (`pi-adapter/host.mjs`) itself via `Pi.Conn` `:launch`, the host connects to
  the edge's local socket (`Polianka.Local`), and we go
  start topic → message → turn events → adapter crash (SIGKILL) → edge relaunch → resume
  (same session file, transcript kept) → second message → clean stop.

  The pi backend is the fake stand-in `pi-adapter/fake-pi.mjs` (echo turns, JSONL
  session file): the real pi needs an LLM provider and login, not available here.

  Run: e2e/run_isolated.sh e2e/pi/pi_topic_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 60_000

  alias Polianka.Pi
  alias Polianka.Pi.Conn

  @host Path.expand("../../pi-adapter/host.mjs", __DIR__)

  setup do
    tmp = Path.join("/tmp", "pe2p#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    sock = Path.join([tmp, "run", "edge.sock"])

    sup =
      case Process.whereis(Polianka.Sessions) do
        nil -> start_supervised!({DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one})
        pid -> pid
      end

    start_supervised!({Polianka.Local, path: sock, name: :e2e_pi_local, router: {Pi, :route_hello, []}})
    on_exit(fn -> File.rm_rf(tmp) end)
    %{tmp: tmp, sock: sock, sup: sup}
  end

  test "pi topic starts, runs turns, survives an adapter crash and resumes", c do
    node = System.find_executable("node") || flunk("node not on PATH")
    id = "pi_e2e_#{System.unique_integer([:positive])}"

    launch = %{cmd: node, args: [@host, "--backend", "fake", "--session-dir", Path.join(c.tmp, "sessions")], sock: c.sock}
    {:ok, ^id} = Pi.start_topic(id: id, topic: "e2e-pi", home: c.tmp, launch: launch, tools: [])
    :ok = Conn.subscribe(id)

    # start: the edge launched the host, it said hello and opened a fresh session
    assert_receive {:pi_event, ^id, %{"type" => "host_ready", "session_file" => file, "entries" => 0}}, 10_000
    assert File.exists?(file)

    # message → turn events
    assert {:ok, %{"disposition" => "handled"}} = Conn.send_message(id, "first")
    assert_receive {:pi_event, ^id, %{"type" => "agent_start"}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: first"}}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "agent_settled"}}, 5_000
    assert %{turns: 1, status: :idle, launches: 1} = Conn.info(id)

    # crash the adapter: Pi.Conn detaches, relaunches, the new host resumes the same file
    %{launcher: launcher} = :sys.get_state(Conn.whereis(id))
    Pi.Adapter.kill(launcher)
    assert_receive {:pi_event, ^id, %{"type" => "adapter_detached"}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "adapter_attached", "resume" => true}}, 10_000
    assert_receive {:pi_event, ^id, %{"type" => "host_ready", "session_file" => ^file, "entries" => 2}}, 10_000
    assert %{launches: 2, attached: true} = Conn.info(id)

    # the resumed session keeps the transcript and runs the next turn
    assert {:ok, %{"total" => 2}} = Conn.command(id, %{"type" => "get_entries"})
    assert {:ok, _} = Conn.send_message(id, "second")
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: second"}}}, 5_000
    assert {:ok, %{"total" => 4}} = Conn.command(id, %{"type" => "get_entries"})

    # a message sent while detached is queued and replayed after the relaunch
    %{launcher: l2} = :sys.get_state(Conn.whereis(id))
    Pi.Adapter.kill(l2)
    assert_receive {:pi_event, ^id, %{"type" => "adapter_detached"}}, 5_000
    assert {:ok, %{"disposition" => d}} = Conn.send_message(id, "while away")
    assert d in ["queued", "handled"]
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: while away"}}}, 10_000

    # clean stop takes the host down with it
    %{launcher: l3} = :sys.get_state(Conn.whereis(id))
    os = Pi.Adapter.os_pid(l3)
    ref = Process.monitor(l3)
    :ok = DynamicSupervisor.terminate_child(c.sup, Conn.whereis(id))
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    {_, 1} = System.cmd("kill", ["-0", "#{os}"], stderr_to_stdout: true)
  end
end
