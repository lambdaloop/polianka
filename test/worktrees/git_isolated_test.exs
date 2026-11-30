defmodule Polianka.Worktrees.GitIsolatedTest do
  use ExUnit.Case, async: true

  @moduletag timeout: 300_000
  import ExUnit.CaptureLog
  alias Polianka.Worktrees.{Git, Repo}

  test "a git call whose process dies from a stray :epipe exit is retried once" do
    n = :counters.new(1, [])

    fun = fn ->
      :counters.add(n, 1, 1)
      if :counters.get(n, 1) == 1, do: exit(:epipe), else: {:ok, "fine", 0}
    end

    log = capture_log(fn -> assert Git.exec_isolated(fun, [timeout: 1000], 2) == {:ok, "fine", 0} end)
    assert log =~ "retrying"
    assert :counters.get(n, 1) == 2
  end

  test "a second death is reported as a failed call, not a crash" do
    capture_log(fn ->
      assert {:ok, "git call died: :epipe", 127} = Git.exec_isolated(fn -> exit(:epipe) end, [timeout: 1000], 2)
    end)
  end

  test "B219: only a call that reads is run again after its runner died, up to three times in all" do
    assert Git.attempts(["status", "--short"]) == 3
    assert Git.attempts(["worktree", "list", "--porcelain"]) == 3
    assert Git.attempts(["commit", "-m", "x"]) == 1
    assert Git.attempts(["-C", "/x", "worktree", "add", "/y"]) == 1
    assert {:ok, "git call died: :epipe", 127} = Git.exec_isolated(fn -> exit(:epipe) end, [timeout: 1000], 1)
  end

  test "real git still works through the isolated runner" do
    assert {:ok, out} = Git.run(File.cwd!(), ["rev-parse", "--is-inside-work-tree"])
    assert String.trim(out) == "true"
  end

  test "crash log names atom and tuple task tags" do
    assert Repo.task_name(:boot_list) == :boot_list
    assert Repo.task_name({:fresh_added, %{}}) == :fresh_added
  end
end
