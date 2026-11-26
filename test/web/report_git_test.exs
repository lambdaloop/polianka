defmodule PoliankaWeb.ReportGitTest do
  # sync: puts a fake `git` first on PATH
  use ExUnit.Case, async: false

  alias PoliankaWeb.ReportLive.Git

  setup do
    dir = Path.join(System.tmp_dir!(), "plk_git_#{System.unique_integer([:positive])}")
    repo = Path.join(dir, "repo")
    bin = Path.join(dir, "bin")
    File.mkdir_p!(repo)
    File.mkdir_p!(bin)
    log = Path.join(dir, "log")

    # a git that always fails like "Invalid revision range", records its call and where its stderr points
    File.write!(Path.join(bin, "git"), """
    #!/bin/sh
    echo called >> "#{log}"
    readlink /proc/self/fd/2 >> "#{log}"
    echo "fatal: Invalid revision range" >&2
    exit 128
    """)

    File.chmod!(Path.join(bin, "git"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)

    on_exit(fn ->
      System.put_env("PATH", path)
      File.rm_rf!(dir)
    end)

    {:ok, repo: repo, log: log}
  end

  defp wt(repo, n),
    do: %{"path" => repo <> "/dev/worktrees/w", "base_commit" => "base#{n}", "last_commit_sha" => "head#{n}"}

  defp calls(log),
    do: if(File.exists?(log), do: log |> File.read!() |> String.split("\n") |> Enum.count(&(&1 == "called")), else: 0)

  test "git's stderr is discarded, not inherited from the VM", c do
    assert Git.commits([wt(c.repo, System.unique_integer([:positive]))]) == []
    assert File.read!(c.log) =~ "/dev/null"
  end

  test "a failed read is cached briefly: a refresh does not run git again", c do
    w = wt(c.repo, System.unique_integer([:positive]))
    assert Git.commits([w]) == []
    assert Git.commits([w]) == []
    assert Git.commits([w]) == []
    assert calls(c.log) == 1
    # another head is its own read
    assert Git.commits([wt(c.repo, System.unique_integer([:positive]))]) == []
    assert calls(c.log) == 2
  end
end
