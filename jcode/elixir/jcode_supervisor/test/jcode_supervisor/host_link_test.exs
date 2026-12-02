defmodule JcodeSupervisor.HostLinkTest do
  # Not async: some tests set POLIANKA_* in the VM environment (Rust and tasks inherit it).
  use ExUnit.Case, async: false

  import JcodeSupervisor.TestHelpers

  alias JcodeProtocol.{Frame, Schema}
  alias JcodeSupervisor.{FakeHost, Parent}

  @moduletag timeout: 30_000

  @env ~w(POLIANKA_HOST_SOCK POLIANKA_HOST_TOKEN POLIANKA_TOPIC_ID POLIANKA_HUB_SESSION JCODE_API_SOCKET)

  setup do
    root = tmp_root()
    File.mkdir_p!(root)
    saved = Map.new(@env, &{&1, System.get_env(&1)})
    Enum.each(@env, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf!(root)
    end)

    %{root: root, log: Path.join(root, "fake.log"), sock: Path.join(root, "host.sock")}
  end

  defp start(ctx, fake_args, opts) do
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
          host_backoff_ms: 50,
          host_backoff_max_ms: 200,
          halt: fn code -> send(test, {:halted, code}) end,
          notify: test
        ],
        opts
      )

    {:ok, pid} = Parent.start(opts)
    ref = Process.monitor(pid)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {pid, ref}
  end

  defp host(ctx, opts \\ []) do
    {:ok, host} = FakeHost.start(ctx.sock, opts)
    on_exit(fn -> if Process.alive?(host), do: FakeHost.stop(host) end)
    host
  end

  defp script(ctx, steps) do
    path = Path.join(ctx.root, "script-#{System.unique_integer([:positive])}.json")
    File.write!(path, JSON.encode!(steps))
    ["--mode", "script", "--mode2", "script", "--script", path]
  end

  defp task_body(ctx, id, shell, session \\ "ses_a") do
    %{
      "session_id" => session,
      "task_id" => id,
      "command" => %{"shell" => shell, "cwd" => ctx.root, "env" => %{}},
      "notify" => true,
      "wake" => true,
      "files" => %{"status" => Path.join(ctx.root, "#{id}.json"), "output" => Path.join(ctx.root, "#{id}.out")}
    }
  end

  defp wait_log(log, event, tries \\ 200) do
    cond do
      Enum.any?(read_log(log), &(&1["event"] == event)) -> :ok
      tries == 0 -> flunk("no #{event} in #{log}")
      true -> Process.sleep(20) && wait_log(log, event, tries - 1)
    end
  end

  defp assert_hello do
    assert_receive {:host, :hello, body}, 5_000
    assert :ok = Schema.validate(%{"$ref" => "#/$defs/HelloJcodeReq"}, body)
    body
  end

  defp assert_ev(type, body) do
    assert_receive {:host, :ev, ^type, ^body}, 5_000
    assert :ok = Schema.validate_body(type, :ev, body)
  end

  defp group_alive?(pgid),
    do: match?({_, 0}, System.cmd("kill", ["-0", "--", "-#{pgid}"], stderr_to_stdout: true))

  test "the token comes from POLIANKA_HOST_TOKEN_FILE, read once and the file deleted", ctx do
    file = Path.join(System.tmp_dir!(), "jst-token-#{System.unique_integer([:positive])}")
    File.write!(file, "tok-file\n")
    System.put_env("POLIANKA_HOST_TOKEN_FILE", file)
    System.put_env("POLIANKA_HOST_TOKEN", "tok-env")

    on_exit(fn ->
      System.delete_env("POLIANKA_HOST_TOKEN_FILE")
      System.delete_env("POLIANKA_HOST_TOKEN")
      File.rm(file)
    end)

    _ = ctx
    assert %{token: "tok-file"} = JcodeSupervisor.Config.host([host_sock: "/x/host.sock"], [])
    refute File.exists?(file)
    # the file is gone: a second read falls back to the variable
    System.delete_env("POLIANKA_HOST_TOKEN_FILE")
    assert %{token: "tok-env"} = JcodeSupervisor.Config.host([host_sock: "/x/host.sock"], [])
  end

  test "no POLIANKA_HOST_SOCK: no host link", ctx do
    {pid, _} = start(ctx, ["--mode", "normal"], [])
    assert_receive {:jcode_supervisor, {:hello, 1, "fresh"}}, 5_000
    assert Parent.info(pid).host_link == nil
    refute_receive {:jcode_supervisor, {:host_link, _}}, 200
  end

  test "hello carries the token and launch identity; host vars kept from Rust and tasks", ctx do
    System.put_env("POLIANKA_HOST_SOCK", ctx.sock)
    System.put_env("POLIANKA_HOST_TOKEN", "hk_test")
    System.put_env("POLIANKA_TOPIC_ID", "topic_1")
    System.put_env("POLIANKA_HUB_SESSION", "ses_hub")
    host(ctx)
    env_file = Path.join(ctx.root, "e1.env")
    steps = [["call", "task.start", task_body(ctx, "e1", "env > #{env_file}")], ["wait_deliver", 1]]
    args = script(ctx, %{"1" => steps}) ++ ["--sessions", "ses_x", "--socket", "/tmp/api.sock"]
    {pid, _} = start(ctx, args, [])

    assert_receive {:jcode_supervisor, {:started, 1, rust_pid}}, 5_000
    body = assert_hello()
    info = Parent.info(pid)

    assert body == %{
             "role" => "jcode",
             "server_id" => info.server_id,
             "os_pid" => String.to_integer(System.pid()),
             "rust_pid" => rust_pid,
             "build_id" => "fake 0.0.0",
             "topic_id" => "topic_1",
             "hub_session" => "ses_hub",
             "harness_socket" => "/tmp/api.sock",
             "sessions" => ["ses_x"],
             "token" => "hk_test"
           }

    assert_ev("jcode.state", %{"state" => "up", "generation" => 1})
    assert_receive {:jcode_supervisor, {:host_link, :connected}}

    wait_log(ctx.log, "script_done")
    [start | _] = read_log(ctx.log)
    assert start["env"]["POLIANKA_TOPIC_ID"] == "topic_1"
    refute Map.has_key?(start["env"], "POLIANKA_HOST_SOCK")
    refute Map.has_key?(start["env"], "POLIANKA_HOST_TOKEN")

    task_env = File.read!(env_file)
    assert task_env =~ "POLIANKA_TOPIC_ID=topic_1"
    refute task_env =~ "POLIANKA_HOST_SOCK"
    refute task_env =~ "POLIANKA_HOST_TOKEN"
  end

  test "no token: hello without one", ctx do
    host(ctx)
    start(ctx, ["--mode", "normal"], host_sock: ctx.sock)
    body = assert_hello()
    refute Map.has_key?(body, "token")
    refute Map.has_key?(body, "topic_id")
    assert body["harness_socket"] == ""
  end

  test "a refused hello is retried with backoff", ctx do
    host(ctx, refuse: 2)
    {pid, _} = start(ctx, ["--mode", "normal"], host_sock: ctx.sock, host_token: "hk_bad")
    assert_receive {:host, :refused, %{"token" => "hk_bad"}}, 5_000
    assert_receive {:jcode_supervisor, {:host_link, {:retry, 50, {:refused, "unknown token"}}}}
    assert_receive {:host, :refused, _}, 5_000
    assert_receive {:jcode_supervisor, {:host_link, {:retry, 100, _}}}
    assert_hello()
    assert_ev("jcode.state", %{"state" => "up", "generation" => 1})
    assert Process.alive?(pid)
    assert %{phase: :up} = Parent.info(pid)
  end

  test "a host that is not there yet, then restarts: jcode keeps running and reconnects", ctx do
    {pid, _} = start(ctx, ["--mode", "normal", "--sessions", "ses_x"], host_sock: ctx.sock)
    assert_receive {:jcode_supervisor, {:host_link, {:retry, 50, {:connect, _}}}}, 5_000
    assert_receive {:jcode_supervisor, {:host_link, {:retry, 200, _}}}, 5_000

    host = host(ctx)
    assert %{"sessions" => ["ses_x"]} = assert_hello()
    assert_ev("jcode.state", %{"state" => "up", "generation" => 1})

    FakeHost.stop(host)
    assert_receive {:jcode_supervisor, {:host_link, :disconnected}}, 5_000
    assert_receive {:jcode_supervisor, {:host_link, {:retry, _, _}}}, 5_000
    assert %{phase: :up, connected: true} = Parent.info(pid)

    host(ctx)
    assert %{"sessions" => ["ses_x"]} = assert_hello()
    assert_ev("jcode.state", %{"state" => "up", "generation" => 1})
    assert Process.alive?(pid)
  end

  test "events: state, session.opened, session.closed, reloading, up again", ctx do
    host(ctx)
    ready = Path.join(ctx.root, "ready")
    session = %{"session_id" => "ses_b", "cwd" => ctx.root}

    gen1 = [
      ["wait_file", ready],
      ["call", "session.open", session],
      ["call", "session.close", %{"session_id" => "ses_b", "reason" => "closed"}],
      ["reload"]
    ]

    start(ctx, script(ctx, %{"1" => gen1, "2" => []}), host_sock: ctx.sock)
    assert_hello()
    assert_ev("jcode.state", %{"state" => "up", "generation" => 1})
    File.write!(ready, "")

    assert_ev("session.opened", %{"session_id" => "ses_b"})
    assert_ev("session.closed", %{"session_id" => "ses_b", "reason" => "closed"})
    assert_ev("jcode.state", %{"state" => "reloading", "generation" => 1})
    assert_ev("jcode.state", %{"state" => "up", "generation" => 2})
    refute_receive {:host, :ev, _, _}, 200
  end

  test "swarm: session.opened carries the session.update fields, work.list has sessions, the cascade closes", ctx do
    host = host(ctx)
    ready = Path.join(ctx.root, "ready")
    listed = Path.join(ctx.root, "listed")
    fields = %{"spawned_by" => "ses_r", "model" => "m-2", "effort" => "low", "spawn_mode" => "inline", "label" => "w"}
    worker = Map.put(fields, "session_id", "ses_w")

    gen1 = [
      ["wait_file", ready],
      ["call", "session.open", %{"session_id" => "ses_r", "cwd" => ctx.root}],
      ["call", "session.open", %{"session_id" => "ses_w", "cwd" => ctx.root}],
      ["call", "session.update", worker],
      ["wait_file", listed],
      ["call", "session.close", %{"session_id" => "ses_r", "reason" => "closed"}],
      ["wait_stop", 1]
    ]

    start(ctx, script(ctx, %{"1" => gen1}), host_sock: ctx.sock)
    assert_hello()
    assert_ev("jcode.state", %{"state" => "up", "generation" => 1})
    File.write!(ready, "")

    assert_ev("session.opened", %{"session_id" => "ses_r"})
    assert_ev("session.opened", %{"session_id" => "ses_w"})
    assert_ev("session.opened", worker)

    id = FakeHost.request(host, "work.list", %{})
    assert_receive {:host, :res, %Frame{id: ^id, ok: true, body: body}}, 5_000
    assert :ok = Schema.validate_body("work.list", :res, body)
    assert body["sessions"] == [%{"session_id" => "ses_r"}, worker]

    id = FakeHost.request(host, "work.list", %{"session_id" => "ses_w"})
    assert_receive {:host, :res, %Frame{id: ^id, ok: true, body: %{"sessions" => [^worker]}}}, 5_000
    File.write!(listed, "")

    assert_ev("session.closed", %{"session_id" => "ses_w", "reason" => "parent_closed"})
    assert_ev("session.closed", %{"session_id" => "ses_r", "reason" => "closed"})
    wait_log(ctx.log, "script_done")
    refute_receive {:host, :ev, "session.closed", _}, 200

    id = FakeHost.request(host, "work.list", %{})
    assert_receive {:host, :res, %Frame{id: ^id, ok: true, body: %{"sessions" => []}}}, 5_000
  end

  test "work.list: tasks and schedules, filtered by session; unknown requests refused", ctx do
    host = host(ctx)
    due = DateTime.utc_now() |> DateTime.add(60, :second) |> DateTime.to_iso8601()
    sched = %{"session_id" => "ses_b", "schedule_id" => "sc1", "at" => due, "task" => "x", "target" => "resume"}

    steps = [
      ["call", "task.start", task_body(ctx, "w1", "sleep 30")],
      ["call", "task.start", task_body(ctx, "w2", "sleep 30", "ses_b")],
      ["call", "schedule.create", Map.put(sched, "priority", "low")]
    ]

    start(ctx, script(ctx, %{"1" => steps}), host_sock: ctx.sock)
    assert_hello()
    wait_log(ctx.log, "script_done")

    id = FakeHost.request(host, "work.list", %{})
    assert_receive {:host, :res, %Frame{id: ^id, ok: true, body: body}}, 5_000
    assert :ok = Schema.validate_body("work.list", :res, body)
    assert %{"schedules" => [%{"schedule_id" => "sc1", "next_fire_at" => ^due}], "tasks" => tasks} = body
    assert tasks |> Enum.map(& &1["task_id"]) |> Enum.sort() == ["w1", "w2"]

    id = FakeHost.request(host, "work.list", %{"session_id" => "ses_b"})
    assert_receive {:host, :res, %Frame{id: ^id, ok: true, body: %{"tasks" => [%{"task_id" => "w2"}]} = body}}, 5_000
    assert [%{"schedule_id" => "sc1"}] = body["schedules"]

    id = FakeHost.request(host, "work.list", %{"session_id" => "ses_a"})
    assert_receive {:host, :res, %Frame{id: ^id, ok: true, body: %{"schedules" => []}}}, 5_000

    id = FakeHost.request(host, "task.start", %{})
    assert_receive {:host, :res, %Frame{id: ^id, ok: false, error: %{"code" => "unknown_type"}}}, 5_000

    id = FakeHost.request(host, "jcode.stop", %{"reason" => "nope"})
    assert_receive {:host, :res, %Frame{id: ^id, ok: false, error: %{"code" => "bad_request"}}}, 5_000
  end

  test "jcode.stop: Rust and every task end, then the reply, then exit 0", ctx do
    host = host(ctx)
    steps = [["call", "task.start", task_body(ctx, "k1", "trap '' TERM; sleep 30 & wait")]]
    server = start(ctx, script(ctx, %{"1" => steps}), host_sock: ctx.sock)
    {pid, ref} = server
    assert_receive {:jcode_supervisor, {:started, 1, rust_pid}}, 5_000
    assert_hello()
    assert_ev("jcode.state", %{"state" => "up", "generation" => 1})
    wait_log(ctx.log, "script_done")
    dir = Parent.info(pid).dir

    [%{"body" => %{"os_pid" => pgid}}] =
      for %{"event" => "res", "type" => "task.start", "frame" => f} <- read_log(ctx.log), do: f

    assert group_alive?(pgid)

    id = FakeHost.request(host, "jcode.stop", %{"reason" => "topic_closed"})
    assert_receive {:jcode_supervisor, {:jcode_stop, "topic_closed"}}, 5_000
    assert_ev("jcode.state", %{"state" => "stopping", "generation" => 1})
    assert_receive {:host, :res, %Frame{id: ^id, ok: true, body: %{}}}, 10_000
    refute os_alive?(rust_pid)
    refute group_alive?(pgid)
    refute File.exists?(dir)

    assert_receive {:halted, 0}, 5_000
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
    assert_receive {:host, :closed}, 5_000
    assert_receive {:jcode_supervisor, {:stop, 0, {:jcode_stop, "topic_closed", _}}}
  end

  test "a crashing host link is restarted after a growing delay, not at once", ctx do
    host(ctx)
    {pid, _} = start(ctx, ["--mode", "normal"], host_sock: ctx.sock, host_backoff_ms: 300, host_backoff_max_ms: 5_000)
    assert_hello()
    link1 = Parent.info(pid).host_link
    # the timer is set after the kill, so the time from the kill to the next hello is a safe lower bound
    t0 = System.monotonic_time(:millisecond)
    Process.exit(link1, :kill)
    assert_receive {:jcode_supervisor, {:host_link_restart, 300}}, 2_000
    assert_hello()
    assert System.monotonic_time(:millisecond) - t0 >= 300

    link2 = Parent.info(pid).host_link
    assert is_pid(link2) and link2 != link1
    t1 = System.monotonic_time(:millisecond)
    Process.exit(link2, :kill)
    assert_receive {:jcode_supervisor, {:host_link_restart, 600}}, 2_000
    assert_hello()
    assert System.monotonic_time(:millisecond) - t1 >= 600
  end
end
