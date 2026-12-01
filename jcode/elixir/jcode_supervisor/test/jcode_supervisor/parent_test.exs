defmodule JcodeSupervisor.ParentTest do
  use ExUnit.Case, async: true

  import JcodeSupervisor.TestHelpers

  alias JcodeSupervisor.Parent

  @moduletag timeout: 30_000

  setup do
    root = tmp_root()
    log = Path.join(root, "fake.log")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, log: log}
  end

  defp start(ctx, fake_args, opts \\ []) do
    test = self()

    opts =
      Keyword.merge(
        [
          binary: fake(),
          args: ["--log", ctx.log | fake_args],
          root: ctx.root,
          heartbeat_ms: 100,
          hello_timeout_ms: 2_000,
          grace_ms: 300,
          halt: fn code -> send(test, {:halted, code}) end,
          notify: test
        ],
        opts
      )

    {:ok, pid} = Parent.start(opts)
    ref = Process.monitor(pid)
    {pid, ref}
  end

  defp assert_stopped({pid, ref}, code) do
    assert_receive {:halted, ^code}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
  end

  test "handshake: env, hello reply, pings answered, sessions kept, shutdown exits 0", ctx do
    server = start(ctx, ["--mode", "shutdown", "--sessions", "ses_x"])
    {pid, _} = server
    assert_receive {:jcode_supervisor, {:started, 1, os_pid}}, 2_000
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    assert_receive {:jcode_supervisor, {:shutdown, "user_quit"}}, 2_000
    assert_receive {:jcode_supervisor, {:exited, 1, 0}}, 2_000
    assert_receive {:jcode_supervisor, {:stop, 0, _}}
    assert_stopped(server, 0)
    refute Process.alive?(pid)

    [start | _] = events = read_log(ctx.log)
    assert start["event"] == "start" and start["pid"] == os_pid
    assert start["env"]["JCODE_GENERATION"] == "1"
    refute Map.has_key?(start["env"], "JCODE_RELOAD_TOKEN")
    sock = start["env"]["JCODE_SUPERVISOR_SOCK"]
    assert Path.basename(sock) == "supervisor.sock"
    dir = Path.dirname(sock)
    assert String.starts_with?(Path.basename(dir), "jcode-srv_")
    refute File.exists?(dir)

    hello = Enum.find(events, &(&1["event"] == "res" and &1["type"] == "hello"))["frame"]
    assert hello["ok"] == true
    body = hello["body"]
    assert body["role"] == "rust" and body["generation"] == 1 and body["granted"] == []
    assert body["held_events"] == 0 and body["heartbeat_ms"] == 100
    assert "jcode-" <> body["server_id"] == Path.basename(dir)
    assert :ok = JcodeProtocol.Schema.validate(%{"$ref" => "#/$defs/HelloRustRes"}, body)

    for type <- ~w(session.open session.close server.shutdown) do
      assert Enum.any?(events, &(&1["event"] == "res" and &1["type"] == type and &1["frame"]["ok"]))
    end
  end

  test "session table and socket dir mode while running", ctx do
    {pid, _} = server = start(ctx, ["--mode", "normal", "--sessions", "ses_a,ses_b"])
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    info = Parent.info(pid)
    assert info.phase == :up and info.connected
    assert Map.keys(info.sessions) == ["ses_a", "ses_b"]
    assert File.stat!(info.dir).access == :read_write
    assert {:ok, %File.Stat{mode: mode}} = File.stat(info.dir)
    assert Bitwise.band(mode, 0o777) == 0o700
    # pings flow and are answered
    Process.sleep(500)
    assert Parent.info(pid).missed == 0
    assert Enum.count(read_log(ctx.log), &(&1["event"] == "ping")) >= 3
    # killing Rust from outside is a crash: exit 1
    System.cmd("kill", ["-KILL", Integer.to_string(info.os_pid)])
    assert_receive {:jcode_supervisor, {:exited, 1, _}}, 2_000
    assert_stopped(server, 1)
  end

  test "exit 0 without shutdown or reload stops with 1", ctx do
    server = start(ctx, ["--mode", "exit_after_hello", "--code", "0"])
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    assert_stopped(server, 1)
  end

  test "non-zero exit stops with 1", ctx do
    server = start(ctx, ["--mode", "exit", "--code", "3"])
    assert_receive {:jcode_supervisor, {:exited, 1, 3}}, 2_000
    assert_stopped(server, 1)
  end

  test "a hello start=reload without a reload in progress is refused", ctx do
    server = start(ctx, ["--mode", "badtoken"], hello_timeout_ms: 600)
    assert_receive {:jcode_supervisor, {:hello_refused, "no reload is in progress"}}, 2_000
    assert_receive {:jcode_supervisor, {:killed, :hello_deadline}}, 2_000
    assert_stopped(server, 1)
    res = Enum.find(read_log(ctx.log), &(&1["event"] == "res"))["frame"]
    assert res["ok"] == false and res["error"]["code"] == "bad_request"
  end

  test "three missed pings: SIGKILL, then stop with 1", ctx do
    server = start(ctx, ["--mode", "nopong"])
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    assert_receive {:jcode_supervisor, {:killed, :missed_pings}}, 2_000
    assert_receive {:jcode_supervisor, {:exited, 1, _}}, 2_000
    assert_stopped(server, 1)
    assert Enum.count(read_log(ctx.log), &(&1["event"] == "ping")) == 3
  end

  test "reload to generation 2 in the same supervisor, original args kept", ctx do
    {pid, _} = server = start(ctx, ["--mode", "reload", "--mode2", "shutdown", "arg with spaces"])
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    assert_receive {:jcode_supervisor, {:reload_begin, token}}, 2_000
    assert "rl-" <> _ = token
    assert_receive {:jcode_supervisor, {:exited, 1, 0}}, 2_000
    assert_receive {:jcode_supervisor, {:started, 2, _}}, 2_000
    assert_receive {:jcode_supervisor, {:hello, 2, "reload"}}, 2_000
    assert_receive {:jcode_supervisor, {:exited, 2, 0}}, 2_000
    assert_stopped(server, 0)
    refute Process.alive?(pid)

    events = read_log(ctx.log)
    [s1, s2] = Enum.filter(events, &(&1["event"] == "start"))
    assert s1["argv"] == s2["argv"]
    assert "arg with spaces" in s2["argv"]
    assert s2["env"]["JCODE_GENERATION"] == "2"
    assert s2["env"]["JCODE_RELOAD_TOKEN"] == token
    assert s1["env"]["JCODE_SUPERVISOR_SOCK"] == s2["env"]["JCODE_SUPERVISOR_SOCK"]

    begin = Enum.find(events, &(&1["event"] == "res" and &1["type"] == "reload.begin"))["frame"]["body"]
    assert begin == %{"reload_token" => token, "deadline_ms" => 2_000}
    hello2 = Enum.find(events, &(&1["event"] == "res" and &1["type"] == "hello" and &1["gen"] == 2))["frame"]
    assert hello2["ok"] and hello2["body"]["generation"] == 2
  end

  test "reload with a wrong token is refused, then the deadline stops", ctx do
    server = start(ctx, ["--mode", "reload", "--mode2", "badtoken"], hello_timeout_ms: 800)
    assert_receive {:jcode_supervisor, {:started, 2, _}}, 2_000
    assert_receive {:jcode_supervisor, {:hello_refused, "reload_token does not match"}}, 2_000
    assert_receive {:jcode_supervisor, {:killed, :hello_deadline}}, 2_000
    assert_stopped(server, 1)
  end

  test "reloaded binary exits before its hello: stop with 1", ctx do
    server = start(ctx, ["--mode", "reload", "--mode2", "exit", "--code", "0"])
    assert_receive {:jcode_supervisor, {:started, 2, _}}, 2_000
    assert_receive {:jcode_supervisor, {:exited, 2, 0}}, 2_000
    refute_received {:jcode_supervisor, {:hello, 2, _}}
    assert_receive {:jcode_supervisor, {:stop, 1, {:rust_exited, 0, :reloading}}}, 2_000
    assert_stopped(server, 1)
  end

  test "reload.cancel goes back to running: a later exit 0 is not a reload", ctx do
    server = start(ctx, ["--mode", "reload_cancel", "--code", "0"])
    assert_receive {:jcode_supervisor, {:reload_begin, _}}, 2_000
    assert_receive {:jcode_supervisor, :reload_cancel}, 2_000
    assert_receive {:jcode_supervisor, {:exited, 1, 0}}, 2_000
    refute_receive {:jcode_supervisor, {:started, 2, _}}, 200
    assert_stopped(server, 1)
  end

  test "no hello within the deadline: SIGKILL and stop with 1", ctx do
    server = start(ctx, ["--mode", "nohello"], hello_timeout_ms: 400)
    assert_receive {:jcode_supervisor, {:started, 1, os_pid}}, 2_000
    assert_receive {:jcode_supervisor, {:killed, :hello_deadline}}, 2_000
    assert_stopped(server, 1)
    Process.sleep(100)
    refute os_alive?(os_pid)
  end

  test "socket closed while Rust lives: killed after the grace period", ctx do
    server = start(ctx, ["--mode", "close"])
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    assert_receive {:jcode_supervisor, :disconnected}, 2_000
    refute_receive {:jcode_supervisor, {:killed, _}}, 150
    assert_receive {:jcode_supervisor, {:killed, :socket_closed}}, 2_000
    assert_stopped(server, 1)
  end

  test "socket closed, reconnect with hello fresh within grace keeps running", ctx do
    {pid, _} = server = start(ctx, ["--mode", "reconnect"], grace_ms: 1_000)
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    assert_receive {:jcode_supervisor, :disconnected}, 2_000
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    refute_receive {:jcode_supervisor, {:killed, _}}, 1_300
    info = Parent.info(pid)
    assert info.connected and info.phase == :up and info.generation == 1
    Process.exit(pid, :kill)
    assert_receive {:DOWN, _, :process, ^pid, :killed}
    System.cmd("kill", ["-KILL", Integer.to_string(info.os_pid)])
    _ = server
  end

  test "bad requests get protocol errors", ctx do
    {pid, _} = start(ctx, ["--mode", "normal"])
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    sock = Parent.info(pid).socket_path
    {:ok, s} = :gen_tcp.connect({:local, sock}, 0, [:binary, active: false, packet: :line])

    send_req = fn id, type, body ->
      :gen_tcp.send(s, JcodeProtocol.Frame.encode!(JcodeProtocol.Frame.req(id, type, body)))
    end

    recv = fn ->
      {:ok, line} = :gen_tcp.recv(s, 0, 2_000)
      JSON.decode!(line)
    end

    send_req.("x1", "session.open", %{})
    assert %{"ok" => false, "error" => %{"code" => "bad_request"}} = recv.()
    info = Parent.info(pid)
    :gen_tcp.close(s)
    Process.exit(pid, :kill)
    System.cmd("kill", ["-KILL", Integer.to_string(info.os_pid)])
  end
end
