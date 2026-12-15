defmodule Polianka.Actions.HubReleaseTest do
  use ExUnit.Case, async: false
  alias Polianka.Actions.HubRelease

  setup do
    prev = System.get_env("POLIANKA_ROLE")

    on_exit(fn ->
      if prev, do: System.put_env("POLIANKA_ROLE", prev), else: System.delete_env("POLIANKA_ROLE")
    end)

    System.put_env("POLIANKA_ROLE", "topic")
    test = self()

    base = fn argv, o ->
      send(test, {:local, argv, o})
      %{code: 0, signal: nil, stdout: "local\n", stderr: "", timed_out: false, error: nil}
    end

    %{base: base, test_pid: test}
  end

  defp decl(name, run), do: %{name: name, run: run}

  defp opts(extra \\ %{}), do: Map.merge(%{timeout_ms: 900_000, on_output: nil}, extra)

  # core's answer to a forwarded run or a status: a done verdict unless `extra` says otherwise
  defp done(extra \\ %{}) do
    {:ok,
     %{
       "t" => "tool_res",
       "ok" => true,
       "details" =>
         Map.merge(
           %{"state" => "done", "ok" => true, "exit" => 0, "output" => "", "timed_out" => false, "error" => nil},
           extra
         )
     }}
  end

  # a tool_req that records each frame (and its timeout) in this process, then answers with `reply`
  defp core(test, reply) do
    fn frame, timeout ->
      send(test, {:core_req, frame, timeout})
      if is_function(reply, 1), do: reply.(frame), else: reply
    end
  end

  test "a topic's hot reload run step is forwarded to core as _hub_run, not run in the sandbox", ctx do
    d = decl("hot-reload-polianka-elixir", ["bash", "/r/scripts/hot-reload.sh"])
    exec = HubRelease.exec_for(d, %{}, ctx.base, tool_req: core(ctx.test_pid, done(%{"output" => "reloaded\n"})))

    r = exec.(["bash", "/r/scripts/hot-reload.sh"], opts())

    assert_received {:core_req, frame, timeout}
    assert frame["tool"] == "_hub_run" and frame["t"] == "tool_req"
    assert frame["args"] == %{"action" => "hot-reload-polianka-elixir"}
    assert String.starts_with?(frame["req_id"], "hub-run-")
    assert timeout == 960_000
    assert r.code == 0 and r.stdout == "reloaded\n" and r.error == nil
    refute_received {:local, _, _}
  end

  test "deploy forwards its commit sha", ctx do
    d = decl("deploy", ["bash", "/r/scripts/deploy-jcode.sh", "/r/jcode", "{sha}"])
    exec = HubRelease.exec_for(d, %{"sha" => "4d8572b6"}, ctx.base, tool_req: core(ctx.test_pid, done()))

    assert %{code: 0} = exec.(["bash", "/r/scripts/deploy-jcode.sh", "/r/jcode", "4d8572b6"], opts())
    assert_received {:core_req, %{"args" => %{"action" => "deploy", "sha" => "4d8572b6"}}, _}
    refute_received {:local, _, _}
  end

  test "relaunch-stale-sessions forwards its dry_run flag to core, not run in the sandbox", ctx do
    d = decl("relaunch-stale-sessions", ["bash", "/r/scripts/relaunch-stale.sh", "{dry_run}"])
    exec = HubRelease.exec_for(d, %{"dry_run" => "false"}, ctx.base, tool_req: core(ctx.test_pid, done()))

    assert %{code: 0} = exec.(["bash", "/r/scripts/relaunch-stale.sh", "false"], opts())
    assert_received {:core_req, frame, timeout}
    assert frame["tool"] == "_hub_run"
    assert frame["args"] == %{"action" => "relaunch-stale-sessions", "dry_run" => "false"}
    assert timeout == 300_000
    assert HubRelease.wait_ms("relaunch-stale-sessions") == 300_000
    assert HubRelease.forwarded?("relaunch-stale-sessions")
    refute_received {:local, _, _}
  end

  test "live-probe forwards its topic and session ids to core, not run in the sandbox", ctx do
    topic = "t_01M7RSD40DESBM5PFYE2XH9JFC"
    session = "s_01M7RSK71ZP0EJNDVY621WQXJ4"
    d = decl("live-probe", ["bash", "/r/scripts/live-probe.sh", "{topic}", "{session}"])
    values = %{"topic" => topic, "session" => session}
    exec = HubRelease.exec_for(d, values, ctx.base, tool_req: core(ctx.test_pid, done()))

    assert %{code: 0} = exec.(["bash", "/r/scripts/live-probe.sh", topic, session], opts())
    assert_received {:core_req, frame, timeout}
    assert frame["tool"] == "_hub_run"
    assert frame["args"] == %{"action" => "live-probe", "topic" => topic, "session" => session}
    assert timeout == 180_000
    assert HubRelease.wait_ms("live-probe") == 180_000
    assert HubRelease.forwarded?("live-probe")
    refute_received {:local, _, _}
  end

  test "a relaunch-stale-sessions start that never got through is refused within its window", ctx do
    d = decl("relaunch-stale-sessions", ["bash", "/r/scripts/relaunch-stale.sh", "{dry_run}"])
    t0 = System.monotonic_time(:millisecond)

    exec =
      HubRelease.exec_for(d, %{"dry_run" => "true"}, ctx.base,
        run: "r7",
        retry_ms: 1,
        start_window_ms: 20,
        wait_ms: 2_000,
        tool_req: core(ctx.test_pid, fn _ -> {:error, :not_sent} end)
      )

    r = exec.(["bash", "/r/scripts/relaunch-stale.sh", "true"], opts())
    assert r.code == nil and r.error =~ "core never got the request"
    assert System.monotonic_time(:millisecond) - t0 < 1_500
    refute_received {:local, _, _}
  end

  test "the health check of a hub release action stays local", ctx do
    d = decl("restart-polianka-elixir", ["bash", "/r/scripts/restart.sh"])
    exec = HubRelease.exec_for(d, %{}, ctx.base, tool_req: core(ctx.test_pid, {:error, :never}))

    exec.(["bash", "/r/scripts/restart.sh", "--check"], opts())
    assert_received {:local, ["bash", "/r/scripts/restart.sh", "--check"], _}
    refute_received {:core_req, _, _}
  end

  test "outside a topic sandbox the run step stays local", ctx do
    System.delete_env("POLIANKA_ROLE")
    d = decl("hot-reload-polianka-elixir", ["bash", "/r/scripts/hot-reload.sh"])
    exec = HubRelease.exec_for(d, %{}, ctx.base, tool_req: core(ctx.test_pid, {:error, :never}))

    exec.(["bash", "/r/scripts/hot-reload.sh"], opts())
    assert_received {:local, _, _}
    refute_received {:core_req, _, _}
  end

  test "other declared actions stay local even in a topic sandbox", ctx do
    d = decl("warm-cache", ["bash", "/r/scripts/relaunch.sh"])
    exec = HubRelease.exec_for(d, %{}, ctx.base, tool_req: core(ctx.test_pid, {:error, :never}))

    exec.(["bash", "/r/scripts/relaunch.sh"], opts())
    assert_received {:local, _, _}
    refute_received {:core_req, _, _}
  end

  test "a refusal from core fails the step with core's text and runs nothing here", ctx do
    d = decl("hot-reload-polianka-elixir", ["bash", "/r/scripts/hot-reload.sh"])

    reply =
      {:ok,
       %{
         "t" => "tool_res",
         "req_id" => "x",
         "ok" => false,
         "text" => "_hub_run refused: this core does not accept remote edges"
       }}

    exec = HubRelease.exec_for(d, %{}, ctx.base, tool_req: core(ctx.test_pid, reply))

    r = exec.(["bash", "/r/scripts/hot-reload.sh"], opts())
    assert r.code == nil and r.error =~ "does not accept remote edges"
    refute_received {:local, _, _}
  end

  test "a lost reply waits for core's verdict and reports its exit, not a failed refusal", ctx do
    d = decl("restart-polianka-elixir", ["bash", "/r/scripts/restart.sh"])

    lost_then_rolled_back = fn
      %{"tool" => "_hub_run"} ->
        {:error, :no_link}

      %{"tool" => "_hub_run_status"} ->
        done(%{
          "ok" => false,
          "exit" => 3,
          "output" => "rolled back\n",
          "line" => "restart-polianka-elixir exit 3 (rolled back to /r/prev)"
        })
    end

    exec =
      HubRelease.exec_for(d, %{}, ctx.base,
        run: "r1",
        poll_ms: 1,
        wait_ms: 60_000,
        tool_req: core(ctx.test_pid, lost_then_rolled_back)
      )

    r = exec.(["bash", "/r/scripts/restart.sh"], opts())

    assert r.code == 3 and r.stdout == "rolled back\n" and r.error == nil
    assert_received {:core_req, %{"tool" => "_hub_run", "req_id" => "hub-run-r1"}, _}
    assert_received {:core_req, %{"tool" => "_hub_run_status", "args" => %{"req_id" => "hub-run-r1"}}, _}
    refute_received {:local, _, _}
  end

  test "a run still going on core is waited for until its verdict", ctx do
    d = decl("deploy", ["bash", "/r/scripts/deploy-jcode.sh", "/r/jcode", "{sha}"])
    Process.put(:polls, 0)

    still_running = fn
      %{"tool" => "_hub_run"} ->
        {:ok, %{"t" => "tool_res", "ok" => true, "details" => %{"state" => "running"}}}

      %{"tool" => "_hub_run_status"} ->
        n = Process.get(:polls) + 1
        Process.put(:polls, n)

        if n < 2,
          do: {:ok, %{"t" => "tool_res", "ok" => true, "details" => %{"state" => "running"}}},
          else: done(%{"output" => "deployed\n"})
    end

    exec =
      HubRelease.exec_for(d, %{"sha" => "4d8572b6"}, ctx.base,
        run: "r3",
        poll_ms: 1,
        wait_ms: 60_000,
        tool_req: core(ctx.test_pid, still_running)
      )

    assert %{code: 0, stdout: "deployed\n", error: nil} =
             exec.(["bash", "/r/scripts/deploy-jcode.sh", "/r/jcode", "4d8572b6"], opts())

    assert Process.get(:polls) == 2
    refute_received {:local, _, _}
  end

  test "no verdict before the deadline fails the step as unknown, naming core's record", ctx do
    d = decl("restart-polianka-elixir", ["bash", "/r/scripts/restart.sh"])

    exec =
      HubRelease.exec_for(d, %{}, ctx.base,
        run: "r2",
        poll_ms: 1,
        wait_ms: 0,
        tool_req: core(ctx.test_pid, fn _ -> {:error, :no_link} end)
      )

    r = exec.(["bash", "/r/scripts/restart.sh"], opts())

    assert r.code == nil
    assert r.error =~ "did not report back before the deadline"
    assert r.error =~ "hub-run-r2.json"
    refute_received {:local, _, _}
  end

  test "a start that never left this node is sent again once the link is back", ctx do
    d = decl("hot-reload-polianka-elixir", ["bash", "/r/scripts/hot-reload.sh"])
    Process.put(:starts, 0)

    link_flap = fn
      %{"tool" => "_hub_run"} ->
        n = Process.get(:starts) + 1
        Process.put(:starts, n)
        if n == 1, do: {:error, :not_sent}, else: done(%{"output" => "reloaded\n"})
    end

    exec =
      HubRelease.exec_for(d, %{}, ctx.base,
        run: "r4",
        retry_ms: 1,
        tool_req: core(ctx.test_pid, link_flap)
      )

    assert %{code: 0, stdout: "reloaded\n", error: nil} = exec.(["bash", "/r/scripts/hot-reload.sh"], opts())
    assert Process.get(:starts) == 2
    refute_received {:local, _, _}
  end

  test "a start that never got through is refused within its window, naming the link", ctx do
    d = decl("restart-polianka-elixir", ["bash", "/r/scripts/restart.sh"])
    t0 = System.monotonic_time(:millisecond)

    exec =
      HubRelease.exec_for(d, %{}, ctx.base,
        run: "r5",
        retry_ms: 1,
        start_window_ms: 20,
        wait_ms: 2_000,
        tool_req: core(ctx.test_pid, fn _ -> {:error, :not_sent} end)
      )

    r = exec.(["bash", "/r/scripts/restart.sh"], opts())
    assert r.code == nil and r.error =~ "core never got the request"
    assert System.monotonic_time(:millisecond) - t0 < 1_500
    refute_received {:local, _, _}
  end

  test "a start lost on the link is sent again when core has no record of the run", ctx do
    d = decl("hot-reload-polianka-elixir", ["bash", "/r/scripts/hot-reload.sh"])
    Process.put(:starts, 0)

    lost_then_no_record = fn
      %{"tool" => "_hub_run"} ->
        n = Process.get(:starts) + 1
        Process.put(:starts, n)
        if n == 1, do: {:error, :no_link}, else: done(%{"output" => "reloaded\n"})

      %{"tool" => "_hub_run_status"} ->
        {:ok, %{"t" => "tool_res", "ok" => false, "text" => "_hub_run_status: no record of hub-run-r6 on this core"}}
    end

    exec =
      HubRelease.exec_for(d, %{}, ctx.base,
        run: "r6",
        poll_ms: 1,
        wait_ms: 2_000,
        tool_req: core(ctx.test_pid, lost_then_no_record)
      )

    assert %{code: 0, stdout: "reloaded\n", error: nil} = exec.(["bash", "/r/scripts/hot-reload.sh"], opts())
    assert Process.get(:starts) == 2
    refute_received {:local, _, _}
  end

  test "core's output reaches the run log once", ctx do
    d = decl("hot-reload-polianka-elixir", ["bash", "/r/scripts/hot-reload.sh"])
    test = ctx.test_pid
    exec = HubRelease.exec_for(d, %{}, ctx.base, tool_req: core(test, done(%{"output" => "line\n"})))

    exec.(["bash", "/r/scripts/hot-reload.sh"], opts(%{on_output: fn out -> send(test, {:logged, out}) end}))
    assert_received {:logged, "line\n"}
  end
end
