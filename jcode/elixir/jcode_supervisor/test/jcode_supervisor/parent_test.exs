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
          outbox: Path.join(ctx.root, "outbox.jsonl"),
          heartbeat_ms: 100,
          hello_timeout_ms: 2_000,
          grace_ms: 300,
          # A POLIANKA_HOST_SOCK in the caller's environment must not reach these tests.
          host_sock: nil,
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
    assert body["role"] == "rust" and body["generation"] == 1 and body["granted"] == JcodeSupervisor.Records.caps()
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
    server = start(ctx, ["--mode", "reload", "--mode2", "badtoken"], hello_timeout_ms: 1_500)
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

  test "a failed reload marks the reload marker failed with the reason, keeping request id and hash", ctx do
    run = Path.join(ctx.root, "run")
    File.mkdir_p!(run)
    marker = Path.join(run, "jcode.reload")
    File.write!(marker, ~s({"request_id":"req-1","hash":"abc","phase":"starting","pid":1,"timestamp":"t"}))

    server =
      start(ctx, ["--mode", "reload", "--mode2", "exit", "--code", "3"], env: [{"JCODE_RUNTIME_DIR", run}])

    assert_receive {:jcode_supervisor, {:exited, 2, 3}}, 2_000
    assert_stopped(server, 1)

    m = JSON.decode!(File.read!(marker))
    assert m["phase"] == "failed"
    assert m["request_id"] == "req-1" and m["hash"] == "abc"
    assert m["pid"] == String.to_integer(System.pid())
    assert m["detail"] =~ "exited with status 3 before its hello"
    refute File.exists?(marker <> ".supervisor-tmp")
  end

  test "a good reload and a plain stop leave the reload marker alone; Rust gets JCODE_SUPERVISOR_PID", ctx do
    run = Path.join(ctx.root, "run")
    File.mkdir_p!(run)
    marker = Path.join(run, "jcode.reload")
    original = ~s({"request_id":"req-2","hash":"h","phase":"starting","pid":1,"timestamp":"t"})
    File.write!(marker, original)

    server = start(ctx, ["--mode", "reload", "--mode2", "shutdown"], env: [{"JCODE_RUNTIME_DIR", run}])
    assert_receive {:jcode_supervisor, {:hello, 2, "reload"}}, 2_000
    assert_stopped(server, 0)
    assert File.read!(marker) == original

    starts = Enum.filter(read_log(ctx.log), &(&1["event"] == "start"))
    assert Enum.all?(starts, &(&1["env"]["JCODE_SUPERVISOR_PID"] == System.pid()))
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

  test "a second fresh hello while Rust is connected is refused, the live connection stays", ctx do
    {pid, _} = start(ctx, ["--mode", "intruder"])
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    assert_receive {:jcode_supervisor, {:hello_refused, _}}, 2_000
    Process.sleep(300)
    refute Enum.any?(read_log(ctx.log), &(&1["event"] == "eof"))
    info = Parent.info(pid)
    assert info.connected and info.phase == :up and info.generation == 1
    Process.exit(pid, :kill)
    assert_receive {:DOWN, _, :process, ^pid, :killed}
    System.cmd("kill", ["-KILL", Integer.to_string(info.os_pid)])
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

  ## Tasks and delivery

  defp script(ctx, steps) do
    path = Path.join(ctx.root, "script-#{System.unique_integer([:positive])}.json")
    File.write!(path, JSON.encode!(steps))
    ["--mode", "script", "--mode2", "script", "--script", path]
  end

  defp task_body(ctx, id, shell, extra \\ %{}) do
    Map.merge(
      %{
        "session_id" => "ses_a",
        "task_id" => id,
        "command" => %{"shell" => shell, "cwd" => ctx.root, "env" => %{}},
        "notify" => true,
        "wake" => true,
        "files" => %{"status" => Path.join(ctx.root, "#{id}.json"), "output" => Path.join(ctx.root, "#{id}.out")}
      },
      extra
    )
  end

  defp responses(log, type), do: for(%{"event" => "res", "type" => ^type, "frame" => f} <- read_log(log), do: f)

  defp delivers(log) do
    for %{"event" => "deliver", "frame" => f} = e <- read_log(log) do
      assert {:ok, frame} = JcodeProtocol.Frame.from_map(f)
      assert :ok = JcodeProtocol.Schema.validate_message(frame)
      Map.put(f, "gen", e["gen"])
    end
  end

  defp assert_valid_res(frame, type) do
    if frame["ok"] do
      assert :ok = JcodeProtocol.Schema.validate_body(type, :res, frame["body"])
    else
      assert :ok = JcodeProtocol.Schema.validate(%{"$ref" => "#/$defs/ErrorCode"}, frame["error"]["code"])
    end

    frame
  end

  defp group_alive?(pgid),
    do: match?({_, 0}, System.cmd("kill", ["-0", "--", "-#{pgid}"], stderr_to_stdout: true))

  test "task.start, duplicate, timeout, cancel and list over the socket, deliver acks", ctx do
    t1 = task_body(ctx, "t1", "echo hello")
    t2 = task_body(ctx, "t2", "sleep 30", %{"timeout_ms" => 200})
    t3 = task_body(ctx, "t3", "sleep 30")

    args =
      script(ctx, %{
        "1" => [
          ["call", "task.start", t1],
          ["wait_deliver", 1],
          ["call", "task.start", t1],
          ["call", "task.start", Map.put(t1, "wake", false)],
          ["call", "task.start", t2],
          ["wait_deliver", 1],
          ["call", "task.start", t3],
          ["call", "task.list", %{"state" => "running"}],
          ["call", "task.cancel", %{"task_id" => "t3"}],
          ["wait_deliver", 1],
          ["call", "task.cancel", %{"task_id" => "nope"}],
          ["call", "task.list", %{}],
          ["call", "task.list", %{"session_id" => "ses_other"}],
          ["call", "server.shutdown", %{"reason" => "user_quit"}],
          ["exit", 0]
        ]
      })

    server = start(ctx, args)
    assert_receive {:jcode_supervisor, {:delivered, "task_done-t1", "accepted"}}, 3_000
    assert_receive {:jcode_supervisor, {:delivered, "task_done-t2", "accepted"}}, 3_000
    assert_receive {:jcode_supervisor, {:delivered, "task_done-t3", "accepted"}}, 3_000
    assert_stopped(server, 0)

    [s1, s1_again, dup, s2, s3] = Enum.map(responses(ctx.log, "task.start"), &assert_valid_res(&1, "task.start"))
    assert s1["ok"] and s1_again["body"] == s1["body"] and s1["body"]["task_id"] == "t1"
    assert %{"ok" => false, "error" => %{"code" => "duplicate"}} = dup
    assert s2["ok"] and s3["ok"]

    [running, all, other] = Enum.map(responses(ctx.log, "task.list"), &assert_valid_res(&1, "task.list"))
    assert [%{"task_id" => "t3", "state" => "running"}] = running["body"]["tasks"]

    assert Enum.map(all["body"]["tasks"], &{&1["task_id"], &1["state"]}) ==
             [{"t1", "completed"}, {"t2", "timed_out"}, {"t3", "cancelled"}]

    assert other["body"]["tasks"] == []

    [cancel, missing] = Enum.map(responses(ctx.log, "task.cancel"), &assert_valid_res(&1, "task.cancel"))
    assert %{"task_id" => "t3", "state" => "cancelled", "finished_at" => _} = cancel["body"]
    assert %{"ok" => false, "error" => %{"code" => "not_found"}} = missing

    [d1, d2, d3] = delivers(ctx.log)
    assert d1["body"]["event_id"] == "task_done-t1" and d1["body"]["wake"] == true

    assert d1["body"]["payload"] == %{
             "task_id" => "t1",
             "state" => "completed",
             "exit_code" => 0,
             "duration_ms" => d1["body"]["payload"]["duration_ms"],
             "notify" => true,
             "tail" => "hello"
           }

    assert %{"state" => "timed_out", "exit_code" => 124} = d2["body"]["payload"]
    assert %{"state" => "cancelled"} = d3["body"]["payload"]
    assert File.read!(Path.join(ctx.root, "outbox.jsonl")) == ""
  end

  test "outbox survives a restart, replays unacked events in order after hello, keeps unacked", ctx do
    outbox = Path.join(ctx.root, "outbox.jsonl")

    events =
      for n <- 1..3 do
        %{"event_id" => "ev#{n}", "session_id" => "ses_a", "kind" => "task_done", "wake" => false, "payload" => %{}}
      end

    Enum.reduce(events, JcodeSupervisor.Outbox.load(outbox), &JcodeSupervisor.Outbox.push(&2, &1))

    # First run answers ev1 with accepted, ev2 with an error, ev3 with session_gone.
    args =
      script(ctx, %{
        "1" => [
          ["wait_deliver", 1],
          ["deliver_result", "error"],
          ["wait_deliver", 1],
          ["deliver_result", "session_gone"],
          ["wait_deliver", 1],
          ["call", "server.shutdown", %{"reason" => "user_quit"}],
          ["exit", 0]
        ]
      })

    server = start(ctx, args)
    assert_receive {:jcode_supervisor, {:delivered, "ev1", "accepted"}}, 3_000
    assert_receive {:jcode_supervisor, {:delivered, "ev3", "session_gone"}}, 3_000
    assert_stopped(server, 0)
    [hello] = responses(ctx.log, "hello")
    assert hello["body"]["held_events"] == 3
    assert Enum.map(delivers(ctx.log), & &1["body"]["event_id"]) == ~w(ev1 ev2 ev3)
    assert Enum.map(JcodeSupervisor.Outbox.load(outbox).events, & &1["event_id"]) == ["ev2"]

    # A new supervisor replays what is left.
    File.rm!(ctx.log)

    args =
      script(ctx, %{"1" => [["wait_deliver", 1], ["call", "server.shutdown", %{"reason" => "user_quit"}], ["exit", 0]]})

    server = start(ctx, args)
    assert_receive {:jcode_supervisor, {:delivered, "ev2", "accepted"}}, 3_000
    assert_stopped(server, 0)
    assert [%{"body" => %{"held_events" => 1}}] = responses(ctx.log, "hello")
    assert JcodeSupervisor.Outbox.load(outbox).events == []
  end

  test "reload keeps tasks: the new generation gets the task_done", ctx do
    t = task_body(ctx, "tr", "sleep 1; echo after-reload")

    args =
      script(ctx, %{
        "1" => [["call", "task.start", t], ["reload"]],
        "2" => [
          ["call", "task.list", %{}],
          ["wait_deliver", 1],
          ["call", "server.shutdown", %{"reason" => "user_quit"}],
          ["exit", 0]
        ]
      })

    server = start(ctx, args)
    assert_receive {:jcode_supervisor, {:hello, 2, "reload"}}, 3_000
    assert_receive {:jcode_supervisor, {:delivered, "task_done-tr", "accepted"}}, 4_000
    assert_stopped(server, 0)

    [started] = responses(ctx.log, "task.start")
    [%{"body" => %{"tasks" => [listed]}}] = responses(ctx.log, "task.list")
    assert listed["task_id"] == "tr" and listed["os_pid"] == started["body"]["os_pid"]

    assert [%{"gen" => 2, "body" => %{"payload" => %{"state" => "completed", "tail" => "after-reload"}}}] =
             delivers(ctx.log)
  end

  test "Rust exits for good: every task group is killed before the halt, events stay queued", ctx do
    args =
      script(ctx, %{
        "1" => [
          ["call", "task.start", task_body(ctx, "k1", "sleep 30")],
          ["call", "task.start", task_body(ctx, "k2", "trap '' TERM; sleep 30 & wait")],
          ["exit", 3]
        ]
      })

    t0 = System.monotonic_time(:millisecond)
    server = start(ctx, args)
    assert_stopped(server, 1)
    assert System.monotonic_time(:millisecond) - t0 < 6_000

    for %{"body" => %{"os_pid" => pgid}} <- responses(ctx.log, "task.start") do
      refute group_alive?(pgid), "task group #{pgid} survived the supervisor stop"
    end

    queued = JcodeSupervisor.Outbox.load(Path.join(ctx.root, "outbox.jsonl")).events
    assert Enum.sort(Enum.map(queued, & &1["payload"]["task_id"])) == ["k1", "k2"]
    assert Enum.all?(queued, &(&1["payload"]["state"] == "cancelled"))
  end

  ## Swarm tree

  defp stops(log), do: for(%{"event" => "session_stop"} = e <- read_log(log), do: Map.put(e["frame"], "gen", e["gen"]))

  defp open(id), do: ["call", "session.open", %{"session_id" => id, "cwd" => "/tmp"}]

  test "session.update is stored, closing a parent stops its workers deepest first and cancels their tasks", ctx do
    go = Path.join(ctx.root, "go")
    w1 = %{"model" => "m-1", "effort" => "high", "spawn_mode" => "headless", "label" => "w1"}

    args =
      script(ctx, %{
        "1" => [
          open("ses_root"),
          open("ses_w1"),
          open("ses_w2"),
          open("ses_w11"),
          open("ses_other"),
          ["call", "session.update", Map.merge(w1, %{"session_id" => "ses_w1", "spawned_by" => "ses_root"})],
          ["call", "session.update", %{"session_id" => "ses_w2", "spawned_by" => "ses_root"}],
          ["call", "session.update", %{"session_id" => "ses_w11", "spawned_by" => "ses_w1"}],
          ["call", "session.update", %{"session_id" => "ses_new", "spawned_by" => "ses_other", "label" => "n"}],
          ["call", "task.start", task_body(ctx, "r1", "sleep 30", %{"session_id" => "ses_root"})],
          ["call", "task.start", task_body(ctx, "k11", "sleep 30", %{"session_id" => "ses_w11"})],
          ["call", "task.start", task_body(ctx, "o1", "sleep 30", %{"session_id" => "ses_other"})],
          ["wait_file", go],
          ["call", "session.close", %{"session_id" => "ses_root", "reason" => "closed"}],
          ["wait_stop", 3],
          ["wait_deliver", 2],
          ["call", "task.list", %{}],
          ["call", "server.shutdown", %{"reason" => "user_quit"}],
          ["exit", 0]
        ]
      })

    {pid, _} = server = start(ctx, args)
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 2_000
    wait_until(fn -> Map.has_key?(Parent.info(pid).sessions, "ses_new") end)
    Process.sleep(300)
    sessions = Parent.info(pid).sessions
    assert Map.take(sessions["ses_w1"], Map.keys(w1)) == w1 and sessions["ses_w1"]["spawned_by"] == "ses_root"
    assert sessions["ses_w11"]["spawned_by"] == "ses_w1"
    assert sessions["ses_new"]["spawned_by"] == "ses_other" and sessions["ses_new"]["label"] == "n"
    File.write!(go, "")

    for sid <- ~w(ses_w11 ses_w1 ses_w2), do: assert_receive({:jcode_supervisor, {:session_stop, ^sid, true}}, 3_000)
    assert_receive {:jcode_supervisor, {:delivered, "task_done-r1", "accepted"}}, 3_000
    assert_receive {:jcode_supervisor, {:delivered, "task_done-k11", "accepted"}}, 3_000
    assert Map.keys(Parent.info(pid).sessions) == ["ses_new", "ses_other"]
    assert_stopped(server, 0)

    assert Enum.all?(responses(ctx.log, "session.update"), &(assert_valid_res(&1, "session.update")["body"] == %{}))

    frames = stops(ctx.log)
    assert Enum.map(frames, & &1["body"]["session_id"]) == ~w(ses_w11 ses_w1 ses_w2)

    for f <- frames do
      assert f["body"]["reason"] == "parent_closed"
      assert :ok = JcodeProtocol.Schema.validate_body("session.stop", :req, f["body"])
    end

    [%{"body" => %{"tasks" => tasks}}] = responses(ctx.log, "task.list")

    assert Enum.sort(Enum.map(tasks, &{&1["task_id"], &1["state"]})) == [
             {"k11", "cancelled"},
             {"o1", "running"},
             {"r1", "cancelled"}
           ]

    assert Enum.sort(Enum.map(delivers(ctx.log), & &1["body"]["payload"]["task_id"])) == ["k11", "r1"]
  end

  test "reload keeps the swarm tree: the new generation's close of the parent stops the worker", ctx do
    args =
      script(ctx, %{
        "1" => [
          open("ses_p"),
          open("ses_c"),
          open("ses_u"),
          ["call", "session.update", %{"session_id" => "ses_c", "spawned_by" => "ses_p", "model" => "m"}],
          ["reload"]
        ],
        "2" => [
          ["stop_result", "error"],
          ["call", "session.close", %{"session_id" => "ses_p", "reason" => "closed"}],
          ["wait_stop", 1],
          ["call", "server.shutdown", %{"reason" => "user_quit"}],
          ["exit", 0]
        ]
      })

    {pid, _} = server = start(ctx, ["--sessions", "ses_p,ses_c,ses_u" | args])
    assert_receive {:jcode_supervisor, {:hello, 2, "reload"}}, 3_000
    assert_receive {:jcode_supervisor, {:session_stop, "ses_c", :error}}, 3_000
    assert Map.keys(Parent.info(pid).sessions) == ["ses_u"]
    assert_stopped(server, 0)
    assert [%{"gen" => 2, "body" => %{"session_id" => "ses_c"}}] = stops(ctx.log)
  end

  defp wait_until(fun, ms \\ 3_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn -> fun.() or (Process.sleep(20) && false) end)
    |> Enum.find(fn ok -> ok or System.monotonic_time(:millisecond) > deadline end)
    |> assert()
  end

  ## Held events (Rust answers `held` while the session is not live)

  defp queue(ctx, ids_sessions) do
    outbox = Path.join(ctx.root, "outbox.jsonl")

    events =
      for {id, session} <- ids_sessions do
        %{"event_id" => id, "session_id" => session, "kind" => "task_done", "wake" => true, "payload" => %{}}
      end

    Enum.reduce(events, JcodeSupervisor.Outbox.load(outbox), &JcodeSupervisor.Outbox.push(&2, &1))
    outbox
  end

  defp shutdown_steps, do: [["call", "server.shutdown", %{"reason" => "user_quit"}], ["exit", 0]]

  test "a held event stays queued, is not resent, and goes again with redelivery on session.open", ctx do
    outbox = queue(ctx, [{"ev1", "ses_a"}])

    args =
      script(ctx, %{
        "1" =>
          [
            ["deliver_result", "held"],
            ["wait_deliver", 1],
            ["pause", 500],
            ["deliver_result", "accepted"],
            ["call", "session.open", %{"session_id" => "ses_a", "cwd" => "/tmp"}],
            ["wait_deliver_total", 2],
            ["call", "session.open", %{"session_id" => "ses_a", "cwd" => "/tmp"}],
            ["pause", 300]
          ] ++ shutdown_steps()
      })

    server = start(ctx, args)
    assert_receive {:jcode_supervisor, {:delivered, "ev1", "held"}}, 3_000
    assert_receive {:jcode_supervisor, {:delivered, "ev1", "accepted"}}, 3_000
    assert_stopped(server, 0)

    assert [first, again] = delivers(ctx.log)
    refute Map.has_key?(first["body"], "redelivery")
    assert again["body"]["redelivery"] == true and again["body"]["event_id"] == "ev1"
    assert JcodeSupervisor.Outbox.load(outbox).events == []
    refute File.exists?(JcodeSupervisor.Outbox.held_path(outbox))
  end

  test "held events survive a restart and go again only for the sessions a hello lists", ctx do
    outbox = queue(ctx, [{"ev1", "ses_a"}, {"ev2", "ses_b"}, {"ev3", "ses_a"}])
    args = script(ctx, %{"1" => [["deliver_result", "held"], ["wait_deliver", 3]] ++ shutdown_steps()})
    server = start(ctx, args)
    assert_stopped(server, 0)
    box = JcodeSupervisor.Outbox.load(outbox)
    assert Enum.map(box.events, & &1["event_id"]) == ~w(ev1 ev2 ev3)
    assert Enum.all?(~w(ev1 ev2 ev3), &JcodeSupervisor.Outbox.held?(box, &1))

    # A new supervisor: the hello lists ses_a only. ev1 is accepted, ev3 held again (not resent after that).
    File.rm!(ctx.log)

    steps =
      [["wait_deliver", 1], ["deliver_result", "held"], ["wait_deliver", 1], ["pause", 500]] ++ shutdown_steps()

    server = start(ctx, ["--sessions", "ses_a" | script(ctx, %{"1" => steps})])
    assert_receive {:jcode_supervisor, {:delivered, "ev1", "accepted"}}, 3_000
    assert_receive {:jcode_supervisor, {:delivered, "ev3", "held"}}, 3_000
    assert_stopped(server, 0)
    assert [%{"body" => %{"held_events" => 3}}] = responses(ctx.log, "hello")

    assert [{"ev1", true}, {"ev3", true}] =
             Enum.map(delivers(ctx.log), &{&1["body"]["event_id"], &1["body"]["redelivery"]})

    box = JcodeSupervisor.Outbox.load(outbox)
    assert Enum.map(box.events, & &1["event_id"]) == ~w(ev2 ev3)
    assert JcodeSupervisor.Outbox.held?(box, "ev2") and JcodeSupervisor.Outbox.held?(box, "ev3")
  end

  @tag :capture_log
  test "a held event older than hold_ms is dropped", ctx do
    outbox = queue(ctx, [{"ev1", "ses_a"}, {"ev2", "ses_b"}])
    args = script(ctx, %{"1" => [["deliver_result", "held"], ["wait_deliver", 1], ["pause", 800]] ++ shutdown_steps()})
    # ev2 is held from an earlier run, long ago: dropped at the hello, before the replay.
    File.write!(JcodeSupervisor.Outbox.held_path(outbox), JSON.encode!(%{"ev2" => 0}))
    server = start(ctx, args, hold_ms: 300)
    assert_receive {:jcode_supervisor, {:held_dropped, "ev2", :expired}}, 3_000
    assert_receive {:jcode_supervisor, {:delivered, "ev1", "held"}}, 3_000
    assert_receive {:jcode_supervisor, {:held_dropped, "ev1", :expired}}, 3_000
    assert_stopped(server, 0)
    assert Enum.map(delivers(ctx.log), & &1["body"]["event_id"]) == ["ev1"]
    assert JcodeSupervisor.Outbox.load(outbox).events == []
  end

  test "closing a session drops its held events, also those of the workers the close cascade stops", ctx do
    outbox = queue(ctx, [{"ev_p", "ses_p"}, {"ev_w", "ses_w"}, {"ev_o", "ses_o"}])
    t = task_body(ctx, "tw", "true", %{"session_id" => "ses_w"})

    args =
      script(ctx, %{
        "1" =>
          [
            ["deliver_result", "held"],
            ["wait_deliver", 3],
            ["call", "task.start", t],
            ["wait_deliver", 1],
            ["call", "session.update", %{"session_id" => "ses_w", "spawned_by" => "ses_p"}],
            ["call", "session.close", %{"session_id" => "ses_p", "reason" => "closed"}],
            ["wait_stop", 1]
          ] ++ shutdown_steps()
      })

    server = start(ctx, args)
    assert_receive {:jcode_supervisor, {:held_dropped, "ev_p", :session_closed}}, 3_000
    assert_receive {:jcode_supervisor, {:held_dropped, "ev_w", :session_closed}}, 3_000
    assert_receive {:jcode_supervisor, {:held_dropped, "task_done-tw", :session_closed}}, 3_000
    assert_stopped(server, 0)
    refute_received {:jcode_supervisor, {:held_dropped, "ev_o", _}}
    box = JcodeSupervisor.Outbox.load(outbox)
    assert Enum.map(box.events, & &1["event_id"]) == ["ev_o"]
    assert JcodeSupervisor.Outbox.held?(box, "ev_o")
  end

  ## Schedules

  defp at(ms), do: DateTime.utc_now() |> DateTime.add(ms, :millisecond) |> DateTime.to_iso8601()

  defp sched(id, at, session \\ "ses_a") do
    %{
      "session_id" => session,
      "schedule_id" => id,
      "at" => at,
      "task" => "t #{id}",
      "target" => "resume",
      "priority" => "normal"
    }
  end

  test "schedule.create, list and cancel over the socket; due and past-due schedules are delivered", ctx do
    s1 = sched("s1", at(3_000))
    s2 = sched("s2", at(60_000), "ses_b")
    every = sched("e", nil) |> Map.delete("at") |> Map.put("every", "30m")

    args =
      script(ctx, %{
        "1" => [
          ["call", "schedule.create", s1],
          ["call", "schedule.create", s1],
          ["call", "schedule.create", s2],
          ["call", "schedule.create", sched("s3", at(60_000))],
          ["call", "schedule.cancel", %{"schedule_id" => "s3"}],
          ["call", "schedule.cancel", %{"schedule_id" => "nope"}],
          ["call", "schedule.create", every],
          ["call", "schedule.list", %{}],
          ["call", "schedule.list", %{"session_id" => "ses_b"}],
          ["call", "session.open", %{"session_id" => "ses_a", "cwd" => "/tmp"}],
          ["call", "session.close", %{"session_id" => "ses_a", "reason" => "closed"}],
          ["call", "schedule.create", sched("old", at(-60_000))],
          ["wait_deliver_total", 2],
          ["call", "schedule.list", %{}]
          | shutdown_steps()
        ]
      })

    server = start(ctx, args)
    assert_receive {:jcode_supervisor, {:delivered, "schedule_fired-old", "accepted"}}, 4_000
    assert_receive {:jcode_supervisor, {:delivered, "schedule_fired-s1", "accepted"}}, 8_000
    assert_stopped(server, 0)

    creates = Enum.map(responses(ctx.log, "schedule.create"), &assert_valid_res(&1, "schedule.create"))
    s1_at = s1["at"]

    assert [
             %{"body" => %{"next_fire_at" => ^s1_at}},
             %{"body" => %{"next_fire_at" => ^s1_at}},
             %{"ok" => true},
             %{"ok" => true},
             %{"ok" => false, "error" => %{"code" => "bad_request"}},
             %{"ok" => true}
           ] = creates

    assert [%{"ok" => true, "body" => %{}}, %{"ok" => true, "body" => %{}}] =
             Enum.map(responses(ctx.log, "schedule.cancel"), &assert_valid_res(&1, "schedule.cancel"))

    [all, only_b, after_fire] = Enum.map(responses(ctx.log, "schedule.list"), &assert_valid_res(&1, "schedule.list"))
    # Closing ses_a keeps its schedule.
    assert Enum.map(all["body"]["schedules"], & &1["schedule_id"]) == ["s1", "s2"]
    assert [Map.put(s2, "next_fire_at", s2["at"])] == only_b["body"]["schedules"]
    assert [%{"schedule_id" => "s2"}] = after_fire["body"]["schedules"]

    assert [
             %{"body" => %{"event_id" => "schedule_fired-old", "kind" => "schedule_fired", "wake" => false}},
             %{"body" => %{"event_id" => "schedule_fired-s1", "session_id" => "ses_a", "payload" => payload}}
           ] = delivers(ctx.log)

    assert payload == %{"schedule_id" => "s1", "at" => s1_at}
    assert JcodeSupervisor.Outbox.events(JcodeSupervisor.Outbox.load(Path.join(ctx.root, "outbox.jsonl"))) == []
  end

  test "a schedule due during a reload stays in the outbox and is delivered after the new hello", ctx do
    s = sched("sr", at(1_000))

    args =
      script(ctx, %{
        "1" => [["call", "schedule.create", s], ["reload"]],
        "2" => [["wait_deliver", 1], ["call", "schedule.list", %{}] | shutdown_steps()]
      }) ++ ["--delay2", "3000"]

    server = start(ctx, args, hello_timeout_ms: 6_000)
    assert_receive {:jcode_supervisor, {:exited, 1, 0}}, 3_000
    outbox = Path.join(ctx.root, "outbox.jsonl")
    # Fired while no jcode Rust is connected: queued on disk.
    wait_until(fn -> File.exists?(outbox) and File.read!(outbox) =~ "schedule_fired-sr" end)
    refute_received {:jcode_supervisor, {:hello, 2, _}}
    assert_receive {:jcode_supervisor, {:hello, 2, "reload"}}, 6_000
    assert_receive {:jcode_supervisor, {:delivered, "schedule_fired-sr", "accepted"}}, 3_000
    assert_stopped(server, 0)

    assert [%{"gen" => 2, "body" => %{"kind" => "schedule_fired", "payload" => %{"schedule_id" => "sr"}}}] =
             delivers(ctx.log)

    assert [%{"body" => %{"schedules" => []}}] = responses(ctx.log, "schedule.list")
  end
end
