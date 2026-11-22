defmodule Polianka.E2E.RelaunchTest do
  @moduledoc """
  The jcode daemon dies (SIGKILL of its run dir) mid-turn while a background bash
  task runs; the node stays up. Session.Server must relaunch the daemon, reattach
  the same jcode session, emit exactly one `turn_failed` "daemon restarted", send
  exactly one resume follow-up naming the lost background task, then complete the
  next turn. No duplicate user events, cost survives in the state file.

  Run: e2e/run_isolated.sh e2e/relaunch/relaunch_test.exs
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 300_000

  @root Path.expand("../..", __DIR__)
  @bin System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/current/jcode")

  test "daemon SIGKILL mid-turn: relaunch, one turn_failed, one resume, next turn completes" do
    dir = Path.join("/tmp/pe-run", "relaunch-#{System.unique_integer([:positive])}")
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

    {out, code} =
      System.cmd(System.find_executable("mix"), ~w(run --no-start --no-compile e2e/relaunch/node.exs) ++ [dir, port],
        cd: @root, env: [{"PE_JCODE_BIN", @bin}, {"JCODE_TEST_SESSION", "1"}], stderr_to_stdout: true)
    System.cmd("kill", ["#{llm_pid}"])
    Polianka.Jcode.Daemon.reap(Path.join(dir, "run"))
    assert code == 0, out
    assert out =~ "DONE"

    line = fn tag -> out |> String.split("\n") |> Enum.find_value(&(String.starts_with?(&1, tag <> " ") && JSON.decode!(String.replace_prefix(&1, tag <> " ", "")))) end
    before = line.("BEFORE")
    aft = line.("AFTER")
    assert out =~ ~r/KILLED [1-9]/, out
    assert aft["new_daemon"], out
    assert aft["idle"], out
    # same jcode session reattached
    assert aft["jsid"] == before["jsid"], out
    assert before["working"] == true
    assert [_ | _] = before["bg"]
    # lost tasks were reported and forgotten
    assert aft["bg"] == []
    assert aft["follow_ups"] == []
    # cost survives: never below what was persisted before the kill
    assert before["cost"]["tokens"] > 0, out
    assert aft["cost"]["tokens"] >= before["cost"]["tokens"], out

    evs = for l <- String.split(File.read!(Path.join(dir, "events-r.jsonl")), "\n", trim: true), do: JSON.decode!(l)
    names = Enum.map(evs, & &1["ev"])
    failed = Enum.filter(evs, &(&1["ev"] == "turn_failed"))
    assert [%{"reason" => "daemon restarted"}] = failed, inspect(names)
    refute "session_errored" in names
    users = Enum.filter(evs, &(&1["ev"] in ["user_message", "user"]))
    resumes = Enum.filter(users, &(inspect(&1) =~ "daemon was restarted"))
    assert length(resumes) == 1, inspect(users)
    assert inspect(resumes) =~ "Background tasks", inspect(resumes)
    ids = for u <- users, u["id"], do: u["id"]
    assert ids == Enum.uniq(ids), inspect(users)
    texts = Enum.map(users, &(&1["text"] || &1["content"]))
    for m <- ["hello", "bg 60", "sleep 20", "hello again"], do: assert(Enum.count(texts, &(&1 == m)) == 1, inspect(users))
    # the resume names the lost task and is sent after the failure
    assert Enum.find_index(evs, &(&1["ev"] == "turn_failed")) < Enum.find_index(evs, &(&1 in resumes))
    # the LLM got the resume once, and the last turn completed
    reqs = llm_log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    assert Enum.count(Enum.uniq(Enum.map(reqs, & &1["last_user"])), &(is_binary(&1) and &1 =~ "daemon was restarted")) == 1
    assert Enum.any?(reqs, &(is_binary(&1["last_user"]) and &1["last_user"] =~ "hello again"))
    assert List.last(names) == "turn_done"
  end
end
