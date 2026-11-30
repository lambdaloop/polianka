defmodule Polianka.Tools.Worktree.GitReadBypassTest do
  @moduledoc """
  hub_git read deny-list: git accepts unique prefixes of long options (`--open-files-in=cmd` is
  `--open-files-in-pager=cmd`, which runs a shell) and clustered short options (`-nO`), so exact-name
  matching let them through.
  """
  use ExUnit.Case, async: true

  @moduletag timeout: 300_000
  alias Polianka.Tools.Worktree.GitTool

  @moduletag :tmp_dir

  describe "git_not_ro/1 refuses abbreviated and clustered forms" do
    test "abbreviated long options" do
      for bad <- [
            ["grep", "--open-files-in=touch /x", "a"],
            ["grep", "--open-files-in-p=touch /x", "a"],
            ["grep", "--open", "a"],
            ["log", "--out=/x"],
            ["log", "--outp=/x"],
            ["diff", "--ext-d"],
            ["diff", "--ext"],
            ["show", "--textc", "HEAD:a"],
            ["cat-file", "--filter", "HEAD:a"],
            ["diff", "--no-ind", "/etc/passwd", "a"],
            ["ls-remote", "--upload=sh", "x"],
            ["log", "--pagin"],
            ["log", "--git=/x"],
            ["log", "--work=/x"],
            ["log", "--exec-p=/x"],
            ["log", "--conf=x"],
            ["blame", "--ignore-revs=/etc/x", "a"],
            ["log", "--contents=/etc/passwd"]
          ] do
        assert GitTool.git_not_ro(bad), inspect(bad)
      end
    end

    test "short options clustered with -O" do
      for bad <- [["grep", "-nO", "a"], ["grep", "-inOvim", "a"], ["grep", "-nOtouch /x", "a"], ["grep", "-O", "a"]] do
        assert GitTool.git_not_ro(bad), inspect(bad)
      end
    end

    test "ordinary read options still pass" do
      for ok <- [
            ["log", "--oneline", "-5"],
            ["log", "--format=%s", "--no-merges"],
            ["log", "--name-only", "--stat", "--author=lili"],
            ["diff", "--stat", "--no-color", "HEAD~1"],
            ["grep", "-n", "-i", "foo", "--", "lib"],
            ["grep", "-e", "foo", "-C", "2"],
            ["log", "--output-indicator-new=+"],
            ["log", "-S", "Foo", "--", "a"],
            ["rev-list", "--remotes", "--branches"],
            ["-C", "x", "status", "--short"]
          ] do
        assert GitTool.git_not_ro(ok) == nil, "#{inspect(ok)}: #{inspect(GitTool.git_not_ro(ok))}"
      end
    end
  end

  test "git grep --open-files-in=<cmd> is refused before it runs the command", %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    for a <- [["init", "-q"], ["config", "user.email", "t@t"], ["config", "user.name", "t"]], do: git!(repo, a)
    File.write!(Path.join(repo, "a.txt"), "needle\n")
    git!(repo, ["add", "a.txt"])
    git!(repo, ["commit", "-qm", "init"])
    pwn = Path.join(dir, "pwned")

    err =
      catch_throw_or_error(fn ->
        GitTool.git_read(%{cwd: repo}, ["grep", "--open-files-in=touch #{pwn}", "needle"])
      end)

    assert inspect(err) =~ "not_read_only"
    refute File.exists?(pwn)
  end

  defp git!(dir, args),
    do: {_, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}])

  defp catch_throw_or_error(fun) do
    fun.()
    :no_error
  catch
    k, v -> {k, v}
  end
end
