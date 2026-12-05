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

  # a tool_req that records the frame and answers with `reply`
  defp core(test, reply) do
    fn frame, timeout ->
      send(test, {:core_req, frame, timeout})
      reply
    end
  end

  test "a topic's hot reload run step is forwarded to core as _hub_run, not run in the sandbox", ctx do
    d = decl("hot-reload-polianka-elixir", ["bash", "/r/scripts/hot-reload.sh"])

    reply =
      {:ok,
       %{
         "t" => "tool_res",
         "ok" => true,
         "details" => %{"exit" => 0, "output" => "reloaded\n", "timed_out" => false, "error" => nil}
       }}

    exec = HubRelease.exec_for(d, %{}, ctx.base, tool_req: core(ctx.test_pid, reply))

    argv = ["bash", "/r/scripts/hot-reload.sh"]
    r = exec.(argv, opts())

    assert_received {:core_req, frame, timeout}
    assert frame["tool"] == "_hub_run" and frame["t"] == "tool_req"
    assert frame["args"] == %{"action" => "hot-reload-polianka-elixir"}
    assert String.starts_with?(frame["req_id"], "hub-run-")
    assert timeout == 900_000 + 60_000
    assert r.code == 0 and r.stdout == "reloaded\n" and r.error == nil
    refute_received {:local, _, _}
  end

  test "deploy forwards its commit sha", ctx do
    d = decl("deploy", ["bash", "/r/scripts/deploy-jcode.sh", "/r/jcode", "{sha}"])

    reply =
      {:ok,
       %{
         "t" => "tool_res",
         "ok" => true,
         "details" => %{"exit" => 0, "output" => "", "timed_out" => false, "error" => nil}
       }}

    exec = HubRelease.exec_for(d, %{"sha" => "4d8572b6"}, ctx.base, tool_req: core(ctx.test_pid, reply))

    assert %{code: 0} = exec.(["bash", "/r/scripts/deploy-jcode.sh", "/r/jcode", "4d8572b6"], opts())
    assert_received {:core_req, %{"args" => %{"action" => "deploy", "sha" => "4d8572b6"}}, _}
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
    d = decl("relaunch-stale-sessions", ["bash", "/r/scripts/relaunch.sh"])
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

  test "no link to core fails the step, with the reason", ctx do
    d = decl("restart-polianka-elixir", ["bash", "/r/scripts/restart.sh"])
    exec = HubRelease.exec_for(d, %{}, ctx.base, tool_req: fn _, _ -> {:error, :no_link} end)

    r = exec.(["bash", "/r/scripts/restart.sh"], opts())
    assert r.code == nil and r.error == "no edge link to core"
    refute_received {:local, _, _}
  end

  test "core's output reaches the run log once", ctx do
    d = decl("hot-reload-polianka-elixir", ["bash", "/r/scripts/hot-reload.sh"])

    reply =
      {:ok,
       %{
         "t" => "tool_res",
         "ok" => true,
         "details" => %{"exit" => 0, "output" => "line\n", "timed_out" => false, "error" => nil}
       }}

    test = ctx.test_pid
    exec = HubRelease.exec_for(d, %{}, ctx.base, tool_req: core(test, reply))

    exec.(["bash", "/r/scripts/hot-reload.sh"], opts(%{on_output: fn out -> send(test, {:logged, out}) end}))
    assert_received {:logged, "line\n"}
  end
end
