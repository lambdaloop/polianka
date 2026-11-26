Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.SandboxRequiredTest do
  use ExUnit.Case, async: false
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness

  setup do
    id = "st-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-l2a-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api)

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, id: id, home: home, run: run, h: h, opts: [id: id, home: home, run: run, cwd: base, policy: %{}]}
  end

  defp wait(f, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn -> f.() end)
    |> Enum.find(fn v ->
      v ||
        (
          Process.sleep(20)
          System.monotonic_time(:millisecond) > deadline
        )
    end)

    f.() || flunk("timed out")
  end

  defp status(id),
    do:
      (try do
         Server.info(id).status
       catch
         _, _ -> nil
       end)

  test "J39: a child never starts without a sandbox when it is required", %{id: id, h: h, opts: opts} do
    Application.put_env(:polianka, :require_child_sandbox, true)
    on_exit(fn -> Application.delete_env(:polianka, :require_child_sandbox) end)
    assert Server.sandbox_refused?(:worker, nil)
    refute Server.sandbox_refused?(:manager, nil)
    refute Server.sandbox_refused?("root", nil)
    refute Server.sandbox_refused?(:worker, %{"profile" => "rw"})
    {:ok, _} = Supervisor.start(opts ++ [role: :worker, sandbox: false])
    wait(fn -> status(id) == :errored end)
    assert FakeHarness.frames(h) == []
  end

  test "J39: off by default, and the manager runs unsandboxed", %{id: id, opts: opts} do
    refute Server.sandbox_refused?(:worker, nil)
    Application.put_env(:polianka, :require_child_sandbox, true)
    on_exit(fn -> Application.delete_env(:polianka, :require_child_sandbox) end)
    {:ok, _} = Supervisor.start(opts ++ [role: :manager, sandbox: false])
    wait(fn -> status(id) == :idle end)
  end

  test "J45: with :require_tool_gate a daemon lacking session_tool_gate parks errored", %{id: id, opts: opts} do
    Application.put_env(:polianka, :require_tool_gate, true)
    on_exit(fn -> Application.delete_env(:polianka, :require_tool_gate) end)
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :errored end)
  end

  test "J45: a daemon with session_tool_gate connects", %{id: id, run: run, h: h, opts: opts} do
    FakeHarness.stop(h)

    {:ok, h2} =
      FakeHarness.start(Daemon.paths(run).api,
        caps: ["session_tool_reattach", "continue_on_disconnect", "session_tool_gate"]
      )

    on_exit(fn -> if Process.alive?(h2), do: FakeHarness.stop(h2) end)
    Application.put_env(:polianka, :require_tool_gate, true)
    on_exit(fn -> Application.delete_env(:polianka, :require_tool_gate) end)
    {:ok, _} = Supervisor.start(opts)
    wait(fn -> status(id) == :idle end)
  end
end
