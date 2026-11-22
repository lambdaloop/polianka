defmodule Polianka.E2E.SandboxTest do
  @moduledoc """
  A real jcode daemon launched by Session.Server inside Polianka.Sandbox
  (bwrap + Landlock via priv/bin/polianka-exec), fake LLM test/support/fake_llm.py
  driving bash calls. Write path W (`w`) and data path D (`data`, data_write):
  write in W ok, write in the repo outside W EROFS, create in D ok, rm in D
  denied by Landlock, ~/.ssh empty, the turn completes, no tool gate calls.

  Run: e2e/run_isolated.sh e2e/sandbox/sandbox_test.exs
  (PE_JCODE_BIN, default ~/.jcode/builds/current/jcode; `make -C native/polianka_exec` first)
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 180_000

  @root Path.expand("../..", __DIR__)
  @bin System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/current/jcode")

  test "sandboxed jcode: W writable, repo EROFS, D create-only, ~/.ssh masked, turn completes" do
    exec = Path.join(@root, "priv/bin/polianka-exec")
    unless File.regular?(exec), do: flunk("build #{exec}: make -C native/polianka_exec")
    dir = Path.join("/tmp/pe-run", "sbx-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    repo = Path.join(dir, "repo")
    for d <- ["w", "data"], do: File.mkdir_p!(Path.join(repo, d))
    File.write!(Path.join(repo, "data/keep"), "k\n")
    home = Path.join(dir, "home")
    run = Path.join(dir, "run")
    File.mkdir_p!(home)
    llm_log = Path.join(dir, "llm.jsonl")
    ssh = Path.join(System.user_home!(), ".ssh")

    cmds = [
      "echo hi > #{repo}/w/a.txt && echo W_OK",
      "echo no > #{repo}/outside.txt 2>&1; echo OUT_RC=$?",
      "echo d > #{repo}/data/new.txt && echo D_CREATE_OK",
      "rm #{repo}/data/new.txt 2>&1; echo RM_RC=$?",
      "echo SSH_COUNT=$(ls -A #{ssh} 2>/dev/null | wc -l)"
    ]

    llm =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary, :exit_status, {:line, 4096},
        args: [Path.join(@root, "test/support/fake_llm.py"), "0"],
        env: [{~c"FAKE_LLM_LOG", String.to_charlist(llm_log)}, {~c"FAKE_LLM_CMDS", String.to_charlist(JSON.encode!(cmds))}]
      ])

    port = receive do {^llm, {:data, {:eol, p}}} -> String.trim(p) after 10_000 -> flunk("fake llm") end
    {:os_pid, llm_pid} = Port.info(llm, :os_pid)
    File.write!(Path.join(home, "config.toml"), """
    [provider]
    default_provider = "fake"
    default_model = "fake"

    [providers.fake]
    type = "openai-compatible"
    base_url = "http://127.0.0.1:#{port}/v1"
    auth = "none"
    default_model = "fake"
    requires_api_key = false

    [[providers.fake.models]]
    id = "fake"
    """)

    sandbox = Polianka.Sandbox.Session.input(id: "sbx", access: %{"write" => ["w"], "data_write" => ["data"], "network" => true},
      repo: repo, cwd: repo, home: home, run: run, landlock: exec)
    id = "sbx-#{System.unique_integer([:positive])}"
    opts = [id: id, home: home, run: run, cwd: repo, jcode_bin: @bin, sandbox: sandbox,
            policy: %{writes: [Path.join(repo, "w")], enabled: ~w(bash write read edit)}, connect_ms: 30_000]
    alias Polianka.Session.Server

    try do
      {:ok, _} = Polianka.Session.Supervisor.start(opts)
      status = fn -> try do Server.info(id).status catch _, _ -> nil end end
      ok = Enum.find_value(1..600, fn _ -> status.() in [:idle, :working] || (Process.sleep(100); nil) end)
      assert ok, "session never connected: #{log_tail(run)}"
      :ok = Server.subscribe(id)
      spawn(fn -> Server.send_message(id, "cmds") end)
      evs = collect([])
      names = Enum.map(evs, & &1["ev"])
      assert List.last(names) == "turn_done", "#{inspect(names)}\n#{log_tail(run)}"
      refute Enum.any?(names, &(&1 in ["turn_failed", "turn_aborted", "error"]))

      outs = llm_log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1) |> Enum.map(& &1["last_tool"]) |> Enum.reject(&is_nil/1)
      all = Enum.join(outs, "\n")
      refute all =~ "tool gate"
      assert all =~ "W_OK"
      assert File.read!(Path.join(repo, "w/a.txt")) == "hi\n"
      assert all =~ "Read-only file system"
      assert all =~ ~r/OUT_RC=[1-9]/
      refute File.exists?(Path.join(repo, "outside.txt"))
      assert all =~ "D_CREATE_OK"
      assert all =~ ~r/RM_RC=[1-9]/
      assert all =~ "Permission denied"
      assert File.exists?(Path.join(repo, "data/new.txt"))
      assert all =~ "SSH_COUNT=0"
      rec = JSON.decode!(File.read!(Path.join(run, "sandbox.json")))
      assert rec["landlock"] == true
      if File.dir?(ssh), do: assert(ssh in rec["masked"])
      # the recorded pid is bwrap
      [pid | _] = String.split(File.read!(Polianka.Jcode.Daemon.paths(run).pid))
      assert File.read!("/proc/#{pid}/cmdline") |> String.split(<<0>>) |> hd() |> Path.basename() == "bwrap"
    after
      _ = DynamicSupervisor.terminate_child(Polianka.Sessions, GenServer.whereis(Polianka.Session.Supervisor.via(id)) || self())
      System.cmd("kill", ["#{llm_pid}"])
      Polianka.Jcode.Daemon.reap(run)
    end
  end

  defp collect(acc) do
    receive do
      {:session_event, _, %{"ev" => e} = ev} when e in ["turn_done", "turn_failed", "turn_aborted"] -> Enum.reverse([ev | acc])
      {:session_event, _, ev} -> collect([ev | acc])
    after 90_000 -> Enum.reverse(acc)
    end
  end

  defp log_tail(run) do
    case File.read(Path.join(run, "bridge.log")) do
      {:ok, b} -> String.slice(b, -3000, 3000)
      _ -> "(no bridge.log)"
    end
  end
end
