defmodule JcodeSupervisor.TasksTest do
  use ExUnit.Case, async: true

  import JcodeSupervisor.TestHelpers

  alias JcodeProtocol.Schema
  alias JcodeSupervisor.Tasks

  @moduletag timeout: 30_000

  setup do
    root = tmp_root()
    File.mkdir_p!(root)
    {:ok, tasks} = Tasks.start_link(owner: self())

    on_exit(fn ->
      File.rm_rf!(root)
    end)

    %{root: root, tasks: tasks}
  end

  defp body(ctx, id, shell, extra \\ %{}) do
    Map.merge(
      %{
        "session_id" => "ses_t",
        "task_id" => id,
        "command" => %{"shell" => shell, "cwd" => ctx.root, "env" => %{"TASK_VAR" => "v1"}},
        "notify" => true,
        "wake" => false,
        "files" => %{
          "status" => Path.join(ctx.root, "#{id}.status.json"),
          "output" => Path.join(ctx.root, "#{id}.output")
        }
      },
      extra
    )
  end

  defp start!(ctx, id, shell, extra \\ %{}) do
    b = body(ctx, id, shell, extra)
    assert :ok = Schema.validate_body("task.start", :req, b)
    assert {:ok, reply} = Tasks.start(ctx.tasks, b)
    assert :ok = Schema.validate_body("task.start", :res, reply)
    reply
  end

  defp await_done(id, timeout \\ 5_000) do
    assert_receive {:tasks, {:done, %{"payload" => %{"task_id" => ^id}} = event}}, timeout
    assert :ok = Schema.validate_body("deliver", :req, event)
    event
  end

  defp gone?(pgid, within_ms) do
    deadline = System.monotonic_time(:millisecond) + within_ms

    Stream.repeatedly(fn ->
      alive = group_alive?(pgid)
      if alive, do: Process.sleep(50)
      alive
    end)
    |> Enum.find(true, fn alive -> not alive or System.monotonic_time(:millisecond) > deadline end)
    |> Kernel.not()
  end

  defp group_alive?(pgid),
    do: match?({_, 0}, System.cmd("kill", ["-0", "--", "-#{pgid}"], stderr_to_stdout: true))

  test "start runs the command in cwd with env, writes output and trailer, delivers task_done", ctx do
    reply = start!(ctx, "t1", "echo out-$TASK_VAR; pwd; echo err >&2; exit 3")
    assert reply["task_id"] == "t1" and is_integer(reply["os_pid"])

    event = await_done("t1")
    assert event["event_id"] == "task_done-t1" and event["session_id"] == "ses_t"
    assert event["kind"] == "task_done" and event["wake"] == false
    payload = event["payload"]
    assert payload["state"] == "failed" and payload["exit_code"] == 3
    assert is_integer(payload["duration_ms"]) and payload["duration_ms"] >= 0
    assert payload["tail"] == "out-v1\n#{ctx.root}\nerr"

    output = File.read!(Path.join(ctx.root, "t1.output"))
    assert output == "out-v1\n#{ctx.root}\nerr\n\n--- Command finished with exit code: 3 ---\n"
    refute File.exists?(Path.join(ctx.root, "t1.status.json"))

    [status] = Tasks.list(ctx.tasks)
    assert :ok = Schema.validate(%{"$ref" => "#/$defs/TaskStatus"}, status)
    assert status["state"] == "failed" and status["exit_code"] == 3 and is_binary(status["finished_at"])
    assert gone?(reply["os_pid"], 1_000)
  end

  test "completed task and bash semantics", ctx do
    start!(ctx, "t2", "x=(a b); echo ${#x[@]}")
    assert %{"payload" => %{"state" => "completed", "exit_code" => 0, "tail" => "2"}} = await_done("t2")
  end

  test "same task_id and body returns the first reply, a different body is a duplicate", ctx do
    reply = start!(ctx, "t3", "sleep 5")
    assert {:ok, ^reply} = Tasks.start(ctx.tasks, body(ctx, "t3", "sleep 5"))
    assert {:error, :duplicate, _} = Tasks.start(ctx.tasks, body(ctx, "t3", "sleep 6"))
    assert [%{"state" => "running"}] = Tasks.list(ctx.tasks)
    {:ok, _} = Tasks.kill_all(ctx.tasks)
    assert gone?(reply["os_pid"], 1_000)
  end

  test "timeout: TERM then KILL, exit 124, timed_out and the timeout line", ctx do
    reply = start!(ctx, "t4", "trap '' TERM; echo begin; sleep 30", %{"timeout_ms" => 300})
    t0 = System.monotonic_time(:millisecond)
    event = await_done("t4", 5_000)
    elapsed = System.monotonic_time(:millisecond) - t0
    assert elapsed >= 2_000, "TERM was ignored, so KILL comes 2 s later (#{elapsed} ms)"
    assert %{"state" => "timed_out", "exit_code" => 124, "tail" => tail} = event["payload"]
    assert tail =~ "begin"

    output = File.read!(Path.join(ctx.root, "t4.output"))
    assert String.ends_with?(output, "\n--- " <> Tasks.timeout_message(300) <> " ---\n")
    refute output =~ "Command finished with exit code"
    assert gone?(reply["os_pid"], 1_000)
  end

  test "timeout message matches jcode Rust" do
    assert Tasks.timeout_message(300) ==
             "Command timed out after 300ms (0.3s). Note: the `timeout` parameter is in MILLISECONDS, not seconds. " <>
               "If you meant a longer limit, pass a larger value (e.g. 600000 = 10min) or omit `timeout`."

    assert Tasks.timeout_message(120_000) == "Command timed out after 120000ms (120.0s)"
    assert Tasks.timeout_message(5_001) == "Command timed out after 5001ms (5.0s)"
    assert Tasks.timeout_message(1_250) =~ "(1.2s)"
    assert Tasks.timeout_message(1_350) =~ "(1.4s)"
  end

  test "cancel: TERM, reply is the final status, child processes go too", ctx do
    reply = start!(ctx, "t5", "sleep 30 & sleep 30; wait")
    assert :pending = Tasks.cancel(ctx.tasks, "t5", "term", :tag5)
    assert_receive {:tasks, {:reply, :tag5, {:ok, status}}}, 3_000
    assert :ok = Schema.validate_body("task.cancel", :res, status)
    assert status["state"] == "cancelled" and status["task_id"] == "t5"
    assert %{"payload" => %{"state" => "cancelled"}} = await_done("t5")
    assert gone?(reply["os_pid"], 1_000)

    assert {:ok, %{"state" => "cancelled"}} = Tasks.cancel(ctx.tasks, "t5", "term", :again)
    assert {:error, :not_found, _} = Tasks.cancel(ctx.tasks, "nope", "term", :x)
  end

  test "cancel with kill", ctx do
    reply = start!(ctx, "t6", "trap '' TERM; sleep 30")
    t0 = System.monotonic_time(:millisecond)
    assert :pending = Tasks.cancel(ctx.tasks, "t6", "kill", :tag6)
    assert_receive {:tasks, {:reply, :tag6, {:ok, %{"state" => "cancelled"}}}}, 2_000
    assert System.monotonic_time(:millisecond) - t0 < 1_500
    assert gone?(reply["os_pid"], 1_000)
  end

  test "list filters by session and state", ctx do
    start!(ctx, "a1", "true")
    await_done("a1")
    start!(ctx, "a2", "sleep 30", %{"session_id" => "ses_other"})
    start!(ctx, "a3", "sleep 30")

    assert ["a1", "a2", "a3"] = Enum.map(Tasks.list(ctx.tasks), & &1["task_id"])
    assert ["a3"] = Enum.map(Tasks.list(ctx.tasks, %{"session_id" => "ses_t", "state" => "running"}), & &1["task_id"])
    assert ["a1"] = Enum.map(Tasks.list(ctx.tasks, %{"state" => "completed"}), & &1["task_id"])
    assert ["a2"] = Enum.map(Tasks.list(ctx.tasks, %{"session_id" => "ses_other"}), & &1["task_id"])

    for s <- Tasks.list(ctx.tasks), do: assert(:ok = Schema.validate(%{"$ref" => "#/$defs/TaskStatus"}, s))
    assert :ok = Schema.validate_body("task.list", :res, %{"tasks" => Tasks.list(ctx.tasks)})
    {:ok, _} = Tasks.kill_all(ctx.tasks)
  end

  test "cancel_sessions cancels the running tasks of those sessions only, delivers their task_done", ctx do
    %{"os_pid" => g1} = start!(ctx, "c1", "sleep 30", %{"session_id" => "ses_x"})
    %{"os_pid" => g2} = start!(ctx, "c2", "trap '' TERM; sleep 30 & wait", %{"session_id" => "ses_y"})
    %{"os_pid" => g3} = start!(ctx, "c3", "sleep 30", %{"session_id" => "ses_z"})
    start!(ctx, "c4", "true", %{"session_id" => "ses_x"})
    await_done("c4")

    assert Enum.sort(Tasks.cancel_sessions(ctx.tasks, ["ses_x", "ses_y", "ses_none"])) == ["c1", "c2"]
    assert %{"payload" => %{"state" => "cancelled"}} = await_done("c1")
    assert %{"payload" => %{"state" => "cancelled"}} = await_done("c2", 8_000)
    assert gone?(g1, 2_000) and gone?(g2, 6_000)
    assert group_alive?(g3)

    states = Map.new(Tasks.list(ctx.tasks), &{&1["task_id"], &1["state"]})
    assert states == %{"c1" => "cancelled", "c2" => "cancelled", "c3" => "running", "c4" => "completed"}
    assert Tasks.cancel_sessions(ctx.tasks, ["ses_x"]) == []
    {:ok, _} = Tasks.kill_all(ctx.tasks)
  end

  test "kill_all ends every group within 5 s, TERM-ignoring ones too, and delivers nothing", ctx do
    r1 = start!(ctx, "k1", "sleep 30")
    r2 = start!(ctx, "k2", "trap '' TERM; sleep 30 & wait")
    t0 = System.monotonic_time(:millisecond)
    {:ok, events} = Tasks.kill_all(ctx.tasks)
    assert System.monotonic_time(:millisecond) - t0 < 5_000
    refute group_alive?(r1["os_pid"])
    assert gone?(r2["os_pid"], 500)
    assert Enum.all?(Tasks.list(ctx.tasks), &(&1["state"] == "cancelled"))
    refute_receive {:tasks, {:done, _}}, 200
    assert Enum.map(events, & &1["payload"]["task_id"]) |> Enum.sort() == ["k1", "k2"]
    assert Enum.all?(events, &(&1["payload"]["state"] == "cancelled"))
    for e <- events, do: assert(:ok = Schema.validate_body("deliver", :req, e))
    assert {:error, :shutting_down, _} = Tasks.start(ctx.tasks, body(ctx, "k3", "true"))
  end

  test "tail keeps the last 20 lines and drops the trailer", ctx do
    start!(ctx, "tl", "seq 1 100")
    %{"payload" => %{"tail" => tail}} = await_done("tl")
    assert tail == Enum.join(81..100, "\n")
  end

  test "bad cwd is a bad_request", ctx do
    b = put_in(body(ctx, "bad", "true"), ["command", "cwd"], Path.join(ctx.root, "missing"))
    assert {:error, :bad_request, _} = Tasks.start(ctx.tasks, b)
  end

  for {name, shell} <- [
        {"TERM-ignoring shell", "trap '' TERM; sleep 60 & sleep 60"},
        {"TERM-ignoring grandchild", "(trap '' TERM; exec sleep 61) & sleep 60"}
      ] do
    test "the task group dies when the VM owning the port is SIGKILLed (#{name})", ctx do
      vm_kill_check(ctx, unquote(shell))
    end
  end

  test "command.env cannot override the wrapper variables", ctx do
    env = %{"JCODE_TASK_COMMAND" => "echo hijacked", "JCODE_TASK_OUTPUT" => Path.join(ctx.root, "other")}
    start!(ctx, "env", "echo real", %{"command" => %{"shell" => "echo real", "cwd" => ctx.root, "env" => env}})
    assert %{"payload" => %{"state" => "completed"}} = await_done("env")
    assert File.read!(Path.join(ctx.root, "env.output")) =~ "real"
    refute File.read!(Path.join(ctx.root, "env.output")) =~ "hijacked"
    refute File.exists?(Path.join(ctx.root, "other"))
  end

  test "delivered tasks beyond the retention count leave the table", ctx do
    {:ok, t} = Tasks.start_link(owner: self(), keep_delivered: 2)
    ctx = %{ctx | tasks: t}

    for i <- 1..4 do
      start!(ctx, "f#{i}", "true")
      await_done("f#{i}")
    end

    start!(ctx, "run", "sleep 30")
    Tasks.forget(t, "run")
    for i <- 1..3, do: Tasks.forget(t, "f#{i}")
    ids = for s <- Tasks.list(t), do: s["task_id"]
    assert ids == ["f2", "f3", "f4", "run"]
    assert {:ok, %{"state" => "cancelled"}} = cancel_sync(t, "run")
  end

  defp cancel_sync(t, id) do
    case Tasks.cancel(t, id, "kill", :tag) do
      :pending ->
        assert_receive {:tasks, {:reply, :tag, res}}, 5_000
        res

      other ->
        other
    end
  end

  defp vm_kill_check(ctx, shell) do
    pidfile = Path.join(ctx.root, "pgid")
    script = Path.join(ctx.root, "owner.exs")

    File.write!(script, """
    {:ok, t} = JcodeSupervisor.Tasks.start_link(owner: self())
    {:ok, r} = JcodeSupervisor.Tasks.start(t, %{
      "session_id" => "s", "task_id" => "vm", "notify" => true, "wake" => false,
      "command" => %{"shell" => #{inspect(shell)}, "cwd" => #{inspect(ctx.root)}},
      "files" => %{"status" => "#{ctx.root}/vm.status", "output" => "#{ctx.root}/vm.output"}})
    File.write!(#{inspect(pidfile)}, "\#{r["os_pid"]} \#{System.pid()}")
    Process.sleep(:infinity)
    """)

    paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])
    port = Port.open({:spawn_executable, System.find_executable("elixir")}, [:binary, args: paths ++ [script]])

    [pgid, vm] =
      Stream.repeatedly(fn ->
        Process.sleep(50)
        File.read(pidfile)
      end)
      |> Enum.find_value(fn
        {:ok, text} -> text |> String.split() |> Enum.map(&String.to_integer/1)
        _ -> nil
      end)

    assert group_alive?(pgid)
    System.cmd("kill", ["-KILL", "#{vm}"])
    assert gone?(pgid, 5_000), "task group #{pgid} still alive 5 s after the VM was killed"
    if Port.info(port), do: Port.close(port)
  end
end
