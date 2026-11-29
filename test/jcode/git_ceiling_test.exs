defmodule Polianka.Jcode.GitCeilingTest do
  use ExUnit.Case, async: true

  alias Polianka.Jcode.{Daemon, Daemon.ToolHomes}

  @moduletag :tmp_dir

  defp git(dir, args, env \\ []),
    do: System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)

  setup %{tmp_dir: tmp} do
    repo = Path.join(tmp, "proj")
    File.mkdir_p!(Path.join(repo, "dev/sessions/x"))
    {_, 0} = git(repo, ["init", "-q"])
    %{repo: repo, cwd: Path.join(repo, "dev/sessions/x")}
  end

  test "a session folder inside its repo still reaches the repo under the ceiling", %{repo: repo, cwd: cwd} do
    env = [{"GIT_CEILING_DIRECTORIES", ToolHomes.git_ceiling(cwd, repo)}]
    assert {top, 0} = git(cwd, ["rev-parse", "--show-toplevel"], env)
    assert Path.basename(String.trim(top)) == "proj"
  end

  test "the cwd-only ceiling hides the repo from a nested session folder (what the repo argument fixes)", %{cwd: cwd} do
    env = [{"GIT_CEILING_DIRECTORIES", ToolHomes.git_ceiling(cwd)}]
    assert {_, 128} = git(cwd, ["rev-parse", "--show-toplevel"], env)
  end

  test "a folder outside the repo keeps its own parent as the ceiling", %{tmp_dir: tmp, repo: repo} do
    other = Path.join(tmp, "other")
    File.mkdir_p!(other)
    assert Path.dirname(other) in String.split(ToolHomes.git_ceiling(other, repo), ":")
  end

  test "the session PATH starts with the repo's pixi env bin when it exists", %{repo: repo, cwd: cwd} do
    opts = [home: "/h", edge: "e", cwd: cwd, repo: repo, path: "/usr/bin"]
    p = %{api: "/a", main: "/m"}
    {_, plain} = List.keyfind(Daemon.launch_env(opts, "/r", p), "PATH", 0)
    assert plain == "/usr/bin"

    bin = Path.join(repo, ".pixi/envs/default/bin")
    File.mkdir_p!(bin)
    {_, path} = List.keyfind(Daemon.launch_env(opts, "/r", p), "PATH", 0)
    assert String.split(path, ":") == [bin, "/usr/bin"]
  end

  test "the daemon env takes the ceiling from the repo", %{repo: repo, cwd: cwd} do
    env = Daemon.launch_env([home: "/h", edge: "e", cwd: cwd, repo: repo], "/r", %{api: "/a", main: "/m"})
    {_, ceil} = List.keyfind(env, "GIT_CEILING_DIRECTORIES", 0)
    assert Path.dirname(repo) in String.split(ceil, ":")
    refute Path.dirname(cwd) in String.split(ceil, ":")
  end
end
