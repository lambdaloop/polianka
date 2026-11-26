defmodule Polianka.HotLoad.CheckoutGuardTest do
  @moduledoc """
  scripts/deploy.sh, hot-reload.sh and restart.sh refuse a checkout that has changed tracked files or untracked source
  files, and name them. Runs the scripts in a throwaway git repo: nothing is built, no node is touched.
  """
  use ExUnit.Case, async: true

  @scripts ~w(build-env.sh deploy.sh hot-reload.sh restart.sh)

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.name=test", "-c", "user.email=test@test", "-c", "commit.gpgsign=false" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    out
  end

  defp repo do
    dir = Path.join(System.tmp_dir!(), "pe_guard_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    File.mkdir_p!(Path.join(dir, "scripts"))
    File.mkdir_p!(Path.join(dir, "lib"))
    for s <- @scripts, do: File.cp!(Path.join("scripts", s), Path.join([dir, "scripts", s]))
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\nend\n")
    File.write!(Path.join(dir, ".gitignore"), "var/\n_build/\n")
    git!(dir, ["init", "-q"])
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", "init"])
    dir
  end

  defp run(dir, script, args \\ []) do
    log = Path.join(dir, "hr.log")

    {out, rc} =
      System.cmd("bash", ["scripts/#{script}" | args],
        cd: dir,
        env: [{"PE_BUILD_LOCAL", "off"}, {"HOT_RELOAD_LOG", log}, {"PE_LOCK_WAIT", "5"}],
        stderr_to_stdout: true
      )

    {rc, out, if(File.exists?(log), do: File.read!(log), else: "")}
  end

  @tag timeout: 120_000
  test "hot reload refuses a changed tracked file and names it, before any node is reached" do
    dir = repo()
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def x, do: 1\nend\n")
    {rc, out, log} = run(dir, "hot-reload.sh")
    assert rc == 5, out
    assert log =~ "refused: checkout not clean" and log =~ "lib/a.ex"
    refute out =~ "node not reachable"
  end

  @tag timeout: 120_000
  test "hot reload refuses a new untracked source file and names it" do
    dir = repo()
    File.write!(Path.join(dir, "lib/new.ex"), "defmodule New do\nend\n")
    {rc, out, log} = run(dir, "hot-reload.sh")
    assert rc == 5, out
    assert log =~ "untracked: lib/new.ex" or log =~ "lib/new.ex"
  end

  @tag timeout: 120_000
  test "hot reload passes the guard on a clean tree and ignores changes under var/" do
    dir = repo()
    File.mkdir_p!(Path.join(dir, "var"))
    File.write!(Path.join(dir, "var/scratch.ex"), "x")
    {_rc, out, log} = run(dir, "hot-reload.sh")
    refute log =~ "refused"
    refute out =~ "refusing"
  end

  @tag timeout: 120_000
  test "deploy refuses a changed tracked file before building anything" do
    dir = repo()
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def x, do: 2\nend\n")
    {rc, out, _} = run(dir, "deploy.sh")
    assert rc == 5, out
    assert out =~ "refusing" and out =~ "changed: lib/a.ex"
    refute File.exists?(Path.join(dir, "_build"))
    refute File.exists?(Path.join(dir, "var/releases"))
  end

  @tag timeout: 120_000
  test "deploy refuses a new untracked source file and names it" do
    dir = repo()
    File.write!(Path.join(dir, "lib/new.ex"), "defmodule New do\nend\n")
    {rc, out, _} = run(dir, "deploy.sh")
    assert rc == 5, out
    assert out =~ "untracked: lib/new.ex"
  end

  @tag timeout: 120_000
  test "restart refuses a changed tracked file before touching the unit" do
    dir = repo()
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def x, do: 3\nend\n")
    {rc, out, _} = run(dir, "restart.sh")
    assert rc == 5, out
    assert out =~ "changed: lib/a.ex"
    refute out =~ "release:"
  end
end
