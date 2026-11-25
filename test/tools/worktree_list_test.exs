defmodule Polianka.Tools.WorktreeListTest do
  # hub_worktree list ran one git status per worktree in a row. dirty_map/1 runs them side by side,
  # so a slow checkout no longer adds its wait to every other worktree in the list.
  use ExUnit.Case, async: false

  alias Polianka.Tools.Worktree

  @n 8

  setup do
    base = Path.join(System.tmp_dir!(), "wtl_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(base, "repo")
    File.mkdir_p!(repo)
    real_git = System.find_executable("git") || "git"
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add -A))
    git!(repo, ~w(commit -q -m init))

    paths =
      for i <- 1..@n do
        p = Path.join(base, "wt#{i}")
        git!(repo, ["worktree", "add", "-q", "-b", "wtl#{i}", p])
        p
      end

    # git status sleeps 1 s, so a sequential pass over @n worktrees takes at least @n s
    wrapper = Path.join(base, "slow-git")
    File.write!(wrapper, "#!/bin/sh\ncase \" $* \" in *\" status \"*) sleep 1 ;; esac\nexec #{real_git} \"$@\"\n")
    File.chmod!(wrapper, 0o755)
    prev = System.get_env("PE_GIT_BIN")
    System.put_env("PE_GIT_BIN", wrapper)

    on_exit(fn ->
      if prev, do: System.put_env("PE_GIT_BIN", prev), else: System.delete_env("PE_GIT_BIN")
      File.rm_rf!(base)
    end)

    {:ok, paths: paths}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  test "dirty_map reports clean and dirty worktrees, keyed by path", %{paths: paths} do
    [dirty_path | _] = paths
    File.write!(Path.join(dirty_path, "new.txt"), "x\n")

    dirty = Worktree.dirty_map(paths)

    assert map_size(dirty) == @n
    assert dirty[dirty_path] == true
    assert paths |> tl() |> Enum.all?(&(dirty[&1] == false))
  end

  test "dirty checks for many worktrees run side by side, not one after another", %{paths: paths} do
    {seq_us, _} = :timer.tc(fn -> Enum.map(paths, &Worktree.dirty_files/1) end)
    {par_us, dirty} = :timer.tc(fn -> Worktree.dirty_map(paths) end)
    IO.puts("[measure] dirty checks for #{@n} worktrees: sequential #{div(seq_us, 1000)} ms, dirty_map #{div(par_us, 1000)} ms")

    assert map_size(dirty) == @n
    assert par_us < seq_us / 2
  end
end
