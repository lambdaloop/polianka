defmodule Polianka.E2E.RealPiTest do
  @moduledoc """
  A REAL pi (the installed `@earendil-works/pi-coding-agent`) on a copy topic:
  the edge launches `pi-adapter/host.mjs --backend pi` in an isolated HOME and
  agent dir (only a cheap provider's key copied in, no extensions/packages, so
  nothing reaches the live hub), runs one turn that calls a hub tool through
  `Polianka.Tools` (outbox captured), then stops the whole `Pi.Conn` (as a node
  stop does: the host dies with it) and starts a fresh one on the same home,
  which resumes the same pi session file and remembers the turn.

  Needs `POLIANKA_REAL_PI_AGENT_DIR` (prepared by `e2e/pi/prep_real_pi.sh`).
  Run: POLIANKA_REAL_PI_AGENT_DIR=... e2e/run_isolated.sh --include real_pi e2e/pi/real_pi_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag :real_pi
  @moduletag timeout: 240_000

  alias Polianka.Pi
  alias Polianka.Pi.Conn

  @host Path.expand("../../pi-adapter/host.mjs", __DIR__)
  @turn_ms 120_000

  setup do
    agent = System.get_env("POLIANKA_REAL_PI_AGENT_DIR") || flunk("POLIANKA_REAL_PI_AGENT_DIR not set (see e2e/pi/prep_real_pi.sh)")
    tmp = Path.join("/tmp", "prealpi#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp, "work"))
    sock = Path.join([tmp, "run", "edge.sock"])

    sup =
      case Process.whereis(Polianka.Sessions) do
        nil -> start_supervised!({DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one})
        pid -> pid
      end

    start_supervised!({Polianka.Local, path: sock, name: :e2e_real_pi_local, router: {Pi, :route_hello, []}})
    on_exit(fn -> File.rm_rf(tmp) end)
    %{tmp: tmp, sock: sock, sup: sup, agent: agent}
  end

  defp start(c, id, me) do
    node = System.find_executable("node") || flunk("node not on PATH")

    launch = %{
      cmd: node,
      args: [@host, "--backend", "pi", "--session-dir", Path.join(c.tmp, "sessions")],
      sock: c.sock,
      cd: Path.join(c.tmp, "work"),
      env: [{"HOME", c.tmp}, {"PI_CODING_AGENT_DIR", c.agent}, {"PI_SKIP_VERSION_CHECK", "1"}, {"JCODE_TEST_SESSION", "1"}]
    }

    ctx = %{
      session_id: id,
      topic: "copy-real-pi",
      cwd: Path.join(c.tmp, "work"),
      edge: "e2e",
      budget_ms: 2_500,
      outbox: fn f -> send(me, {:outbox, f}); :ok end
    }

    tools = Enum.filter(Polianka.Tools.specs(), &(&1["name"] == "hub_post"))
    {:ok, ^id} = Pi.start_topic(id: id, topic: "copy-real-pi", home: Path.join(c.tmp, "home"), launch: launch, tools: tools, tool_ctx: ctx)
    :ok = Conn.subscribe(id)
  end

  defp text(%{"content" => c}) when is_list(c), do: c |> Enum.map(&(&1["text"] || "")) |> Enum.join()
  defp text(%{"content" => c}) when is_binary(c), do: c
  defp text(_), do: ""

  defp settle(id, acc \\ []) do
    receive do
      {:pi_event, ^id, %{"type" => "turn_end", "message" => m}} -> settle(id, [text(m) | acc])
      {:pi_event, ^id, %{"type" => "agent_end"}} -> Enum.reverse(acc)
      {:pi_event, ^id, %{"type" => "errored"} = e} -> flunk("errored: #{inspect(e)}")
    after
      @turn_ms -> flunk("no agent_end in #{@turn_ms} ms, got #{inspect(acc)}")
    end
  end

  test "real pi: start, one turn with a hub tool, resume after a restart", c do
    id = "pi_real_#{System.unique_integer([:positive])}"
    start(c, id, self())

    assert_receive {:pi_event, ^id, %{"type" => "host_ready", "session_file" => file, "model" => model}}, 30_000
    assert %{"provider" => _} = model

    {:ok, _} =
      Conn.send_message(id, "Call the hub_post tool exactly once with takeaway \"pi-e2e-ok\". Then answer with the single word DONE.")

    assert_receive {:pi_event, ^id, %{"type" => "tool_execution_end", "toolName" => "hub_post"} = te}, @turn_ms
    refute te["isError"]
    assert_receive {:outbox, %{"tool" => "hub_post", "args" => %{"takeaway" => "pi-e2e-ok"}}}, 5_000
    texts = settle(id)
    assert Enum.any?(texts, &(&1 =~ "DONE"))

    # "node restart": the whole Pi.Conn goes away (its host with it), a new one starts on the same home
    %{launcher: l} = :sys.get_state(Conn.whereis(id))
    os = Pi.Adapter.os_pid(l)
    :ok = DynamicSupervisor.terminate_child(c.sup, Conn.whereis(id))
    {_, 1} = System.cmd("kill", ["-0", "#{os}"], stderr_to_stdout: true)

    start(c, id, self())
    assert_receive {:pi_event, ^id, %{"type" => "adapter_attached", "resume" => true}}, 30_000
    assert_receive {:pi_event, ^id, %{"type" => "host_ready", "session_file" => ^file, "entries" => n}}, 30_000
    assert n > 0

    {:ok, _} = Conn.send_message(id, "What takeaway did you post with hub_post? Answer with only the takeaway text.")
    texts = settle(id)
    assert Enum.any?(texts, &(&1 =~ "pi-e2e-ok"))

    :ok = DynamicSupervisor.terminate_child(c.sup, Conn.whereis(id))
  end
end
