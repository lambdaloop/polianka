defmodule Polianka.E2E.PiSandboxTest do
  @moduledoc """
  A pi topic inside the session sandbox: the edge launches the Node pi host
  through `Polianka.Pi.Sandbox` (bwrap + Landlock via priv/bin/polianka-exec),
  the host reaches the edge's local socket bound in, and the fake pi's `sh:`
  turns (standing in for pi's bash tool) run as children of the sandboxed host.

  Run: make -C native/polianka_exec && e2e/run_isolated.sh e2e/pi/pi_sandbox_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 60_000

  alias Polianka.Pi
  alias Polianka.Pi.Conn

  @host Path.expand("../../pi-adapter/host.mjs", __DIR__)
  @exec Path.expand("../../priv/bin/polianka-exec", __DIR__)

  setup do
    t = Path.join(System.tmp_dir!(), "pe2s#{System.unique_integer([:positive])}")
    for d <- ~w(repo/w repo/data repo/dev home/.ssh home/.config/polianka home/.pi/agent run), do: File.mkdir_p!(Path.join(t, d))
    t = Polianka.Guard.Paths.os_realpath(t)
    File.write!("#{t}/repo/data/keep.txt", "keep\n")
    File.write!("#{t}/repo/README", "readme\n")
    sock = "#{t}/run/edge.sock"

    sup =
      case Process.whereis(Polianka.Sessions) do
        nil -> start_supervised!({DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one})
        pid -> pid
      end

    start_supervised!({Polianka.Local, path: sock, name: :e2e_pi_sbx_local, router: {Pi, :route_hello, []}})
    on_exit(fn -> File.rm_rf(t) end)
    %{t: t, sock: sock, sup: sup}
  end

  defp say(id, text) do
    {:ok, _} = Conn.send_message(id, text)
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => out}}}, 10_000
    out
  end

  test "pi host and its bash children run sandboxed", c do
    node = System.find_executable("node") || flunk("node not on PATH")
    File.exists?(@exec) || flunk("build priv/bin/polianka-exec: make -C native/polianka_exec")
    id = "pi_sbx_#{System.unique_integer([:positive])}"
    t = c.t

    inp = %{session: id, access: %{"write" => ["w"], "data_write" => ["data"]}, repo: "#{t}/repo", cwd: "#{t}/repo",
            private_tmp: "#{t}/ptmp", home: "#{t}/home", config_dir: "#{t}/home/.config/polianka",
            landlock: @exec}
    launch = %{cmd: node, args: [@host, "--backend", "fake", "--session-dir", "#{t}/sessions"], sock: c.sock,
               cd: "#{t}/repo", sandbox: inp}
    {:ok, ^id} = Pi.start_topic(id: id, topic: "e2e-pi-sbx", home: "#{t}/sessions", launch: launch, tools: [])
    :ok = Conn.subscribe(id)
    assert_receive {:pi_event, ^id, %{"type" => "host_ready"}}, 15_000

    # prompt round trip over the bound socket
    assert say(id, "hello") == "echo: hello"
    assert say(id, "sh:echo $POLIANKA_SANDBOX $POLIANKA_PI_SANDBOX") == "sh exit=0: code_rw 1"

    # write in W ok
    assert say(id, "sh:echo hi > w/out.txt && cat w/out.txt") == "sh exit=0: hi"
    assert File.read!("#{t}/repo/w/out.txt") == "hi\n"

    # write elsewhere in the repo fails
    assert say(id, "sh:echo x > README") =~ ~r/^sh exit=[1-9]/
    assert say(id, "sh:touch other.txt") =~ ~r/^sh exit=[1-9]/
    refute File.exists?("#{t}/repo/other.txt")
    assert File.read!("#{t}/repo/README") == "readme\n"

    # data path: append ok, rm fails
    assert say(id, "sh:echo more >> data/keep.txt") == "sh exit=0:"
    assert say(id, "sh:rm data/keep.txt") =~ ~r/^sh exit=[1-9]/
    assert File.exists?("#{t}/repo/data/keep.txt")

    # credentials masked: the user's real ~/.ssh is an empty tmpfs inside (default user_home)
    if File.ls!(Path.join(System.user_home!(), ".ssh")) != [] do
      assert say(id, "sh:ls -A ~/.ssh | wc -l") == "sh exit=0: 0"
    end

    # clean stop takes the sandbox down
    %{launcher: l} = :sys.get_state(Conn.whereis(id))
    os = Pi.Adapter.os_pid(l)
    ref = Process.monitor(l)
    :ok = DynamicSupervisor.terminate_child(c.sup, Conn.whereis(id))
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    Process.sleep(200)
    {_, 1} = System.cmd("kill", ["-0", "#{os}"], stderr_to_stdout: true)
    {out, _} = System.cmd("pgrep", ["-f", "--", "session-id #{id}"], stderr_to_stdout: true)
    assert String.trim(out) == ""
  end
end
