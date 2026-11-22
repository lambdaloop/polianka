defmodule Polianka.E2E.DeployMidTurnTest do
  @moduledoc """
  A node restart (SIGKILL, as in a deploy) in the middle of a turn that started a
  background bash task: the restarted node reattaches to the same jcode session,
  the background task's wake reaches it, and the wake turn completes. 0 aborts:
  no `turn_failed`, no "tool gate unavailable", the LLM sees the bash output.

  Two kill points:
    * `tool_done`: after jcode answered the bash call (bg task running). Any jcode.
    * `tool_start`: while the guard gate for bash is still pending. Needs a jcode
      with the `session_tool_reattach` capability (master >= 899b74eb8a), set by
      PE_JCODE_BIN_REATTACH; skipped otherwise.

  Binary swap: a new jcode binary path configured mid-turn is picked up only after
  `turn_done` (the turn is not aborted), then the next turn runs on the new daemon.

  Each phase is its own BEAM (`e2e/deploy_mid_turn/node.exs`), so the kill is a
  real node death. Private everything: JCODE_HOME/run dirs under /tmp/pe-run,
  JCODE_TEST_SESSION=1, fake LLM test/support/fake_llm.py.

  Run: mix test --include e2e e2e/deploy_mid_turn/deploy_mid_turn_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 400_000

  @root Path.expand("../..", __DIR__)
  @bin System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/versions/3780cbe6c/jcode")

  defp run(kill_on, bin, phases \\ ["a", "b"]) do
    dir = Path.join("/tmp/pe-run", "dmt-#{kill_on}-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    llm_log = Path.join(dir, "llm.jsonl")

    llm =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary, :exit_status, {:line, 4096},
        args: [Path.join(@root, "test/support/fake_llm.py"), "0"],
        env: [{~c"FAKE_LLM_LOG", String.to_charlist(llm_log)}]
      ])

    port = receive do {^llm, {:data, {:eol, p}}} -> String.trim(p) after 10_000 -> flunk("fake llm") end
    {:os_pid, llm_pid} = Port.info(llm, :os_pid)

    env = [{"DMT_KILL_ON", kill_on}, {"DMT_BG_SECS", "6"}, {"PE_JCODE_BIN", bin}, {"JCODE_TEST_SESSION", "1"}]
    mix = System.find_executable("mix")
    node = fn phase ->
      System.cmd(mix, ~w(run --no-start --no-compile e2e/deploy_mid_turn/node.exs) ++ [phase, dir, port],
        cd: @root, env: env, stderr_to_stdout: true)
    end

    [{out_a, code_a}, {out_b, code_b}] =
      case Enum.map(phases, node) do
        [one] -> [one, {"", 0}]
        two -> two
      end
    System.cmd("kill", ["#{llm_pid}"])
    Polianka.Jcode.Daemon.reap(Path.join(dir, "run"))
    reqs = llm_log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    evs = for p <- phases, f = "events-#{p}.jsonl", l <- String.split(File.read!(Path.join(dir, f)), "\n", trim: true),
              do: JSON.decode!(l)
    %{a: {out_a, code_a}, b: {out_b, code_b}, reqs: reqs, evs: evs, dir: dir}
  end

  defp assert_no_aborts(r) do
    {out_a, code_a} = r.a
    {out_b, code_b} = r.b
    assert out_a =~ "MIDTURN"
    assert code_a == 137, out_a
    assert code_b == 0, out_b
    assert out_b =~ "DONE"
    refute Enum.any?(r.evs, &(&1["ev"] in ["turn_failed", "turn_aborted", "error"])), inspect(Enum.map(r.evs, & &1["ev"]))
    all = Enum.map_join(r.reqs, "\n", & &1["last_user"]) <> Enum.map_join(r.evs, "\n", &JSON.encode!/1)
    refute all =~ "tool gate unavailable"
    refute all =~ "was not run"
    # the wake turn's request carries the finished bash output
    assert Enum.any?(r.reqs, &(&1["last_user"] =~ "bg-done"))
    # and that turn ended on the restarted node
    assert List.last(r.evs)["ev"] == "turn_done"
  end

  test "kill after the bg bash call returned: the wake reaches the restarted node" do
    assert_no_aborts(run("tool_done", @bin))
  end

  test "kill while the bash gate is pending: the restarted node answers it (session_tool_reattach)" do
    case System.get_env("PE_JCODE_BIN_REATTACH") do
      nil -> IO.puts("skip: set PE_JCODE_BIN_REATTACH to a jcode >= 899b74eb8a")
      bin -> assert_no_aborts(run("tool_start", bin))
    end
  end

  test "binary swap configured mid-turn happens after turn_done, the turn is not aborted" do
    r = run("none", @bin, ["swap"])
    {out, code} = r.a
    assert code == 0, out
    assert out =~ "MIDTURN swaps=0"
    assert out =~ "TURN1_DONE swaps=0"
    assert out =~ "SWAPPED_AT_IDLE launched_new=true"
    assert out =~ "DONE"
    evs = Enum.map(r.evs, & &1["ev"])
    refute Enum.any?(evs, &(&1 in ["turn_failed", "turn_aborted", "error", "session_errored"])), inspect(evs)
    assert Enum.count(evs, &(&1 == "turn_done")) == 2
    assert Enum.any?(r.reqs, &(&1["last_user"] =~ "after-swap"))
  end
end
