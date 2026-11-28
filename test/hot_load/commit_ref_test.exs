defmodule Polianka.HotLoad.CommitRefTest do
  @moduledoc """
  deploy.sh, hot-reload.sh and restart.sh take a commit and refuse one that is not on main (spec rule 1), and the
  helpers in build-env.sh resolve and detach it. Runs the scripts in a throwaway git repo with commits on main and on a
  side branch: nothing is built, no node is touched.
  """
  use ExUnit.Case, async: true

  @scripts ~w(build-env.sh deploy.sh hot-reload.sh restart.sh restart-finish.sh)

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-c", "user.name=test", "-c", "user.email=test@test", "-c", "commit.gpgsign=false" | args],
        cd: dir,
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  # main has c1 then c2; branch side has s1 off c1, so s1 is not on main
  defp repo do
    dir = Path.join(System.tmp_dir!(), "pe_ref_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    File.mkdir_p!(Path.join(dir, "scripts"))
    File.mkdir_p!(Path.join(dir, "lib"))
    for s <- @scripts, do: File.cp!(Path.join("scripts", s), Path.join([dir, "scripts", s]))
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\nend\n")
    File.write!(Path.join(dir, ".gitignore"), "var/\n_build/\n")
    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", "c1"])
    git!(dir, ["checkout", "-q", "-b", "side"])
    File.write!(Path.join(dir, "lib/s.ex"), "defmodule S do\nend\n")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", "s1"])
    git!(dir, ["checkout", "-q", "main"])
    File.write!(Path.join(dir, "lib/m.ex"), "defmodule M do\nend\n")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", "c2"])
    dir
  end

  defp run(dir, script, args) do
    log = Path.join(dir, "hr.log")

    {out, rc} =
      System.cmd("bash", ["scripts/#{script}" | args],
        cd: dir,
        env: [{"PE_BUILD_LOCAL", "off"}, {"HOT_RELOAD_LOG", log}, {"PE_LOCK_WAIT", "5"}],
        stderr_to_stdout: true
      )

    {rc, out, if(File.exists?(log), do: File.read!(log), else: "")}
  end

  # runs pe_resolve_commit from build-env.sh with the ref in $REF ("" = the main tip)
  defp resolve(dir, ref) do
    {out, rc} =
      System.cmd("bash", ["-c", ~s(. scripts/build-env.sh && pe_resolve_commit "$REF")],
        cd: dir,
        env: [{"ROOT", dir}, {"PE_BUILD_LOCAL", "off"}, {"REF", ref}],
        stderr_to_stdout: true
      )

    {String.trim(out), rc}
  end

  @tag timeout: 120_000
  test "deploy refuses a commit that is not on main, before it builds or makes a release" do
    dir = repo()
    s1 = git!(dir, ["rev-parse", "side"])
    {rc, out, _} = run(dir, "deploy.sh", [s1])
    assert rc == 5, out
    assert out =~ "not on main"
    refute File.exists?(Path.join(dir, "var/releases"))
    refute File.exists?(Path.join(dir, "_build"))
  end

  @tag timeout: 120_000
  test "hot reload refuses a commit that is not on main, and reaches no node" do
    dir = repo()
    s1 = git!(dir, ["rev-parse", "side"])
    {rc, out, log} = run(dir, "hot-reload.sh", [s1])
    assert rc == 5, out
    assert out <> log =~ "not on main"
    refute out =~ "node not reachable"
  end

  @tag timeout: 120_000
  test "restart refuses a commit that is not on main before it restarts anything" do
    dir = repo()
    s1 = git!(dir, ["rev-parse", "side"])
    {rc, out, _} = run(dir, "restart.sh", [s1])
    assert rc == 5, out
    assert out =~ "not on main"
    refute out =~ "release:"
  end

  test "a commit on main resolves, its ancestors too, and a commit off main is refused" do
    dir = repo()
    main = git!(dir, ["rev-parse", "main"])
    c1 = git!(dir, ["rev-parse", "main~1"])
    s1 = git!(dir, ["rev-parse", "side"])

    assert {^main, 0} = resolve(dir, "")
    assert {^c1, 0} = resolve(dir, c1)
    assert {out, 1} = resolve(dir, s1)
    assert out =~ "not on main"
  end

  test "pe_detach_at leaves the release checkout detached at the sha, and main where it was" do
    dir = repo()
    c1 = git!(dir, ["rev-parse", "main~1"])
    main = git!(dir, ["rev-parse", "main"])

    {_, 0} =
      System.cmd("bash", ["-c", ~s(. scripts/build-env.sh && pe_detach_at "$REF")],
        cd: dir,
        env: [{"ROOT", dir}, {"PE_BUILD_LOCAL", "off"}, {"REF", c1}],
        stderr_to_stdout: true
      )

    assert git!(dir, ["rev-parse", "--abbrev-ref", "HEAD"]) == "HEAD"
    assert git!(dir, ["rev-parse", "HEAD"]) == c1
    assert git!(dir, ["status", "--porcelain"]) == ""
    refute File.exists?(Path.join(dir, "lib/m.ex"))
    assert git!(dir, ["rev-parse", "main"]) == main
  end

  defp sh(dir, script, env) do
    System.cmd("bash", ["-c", ~s(. scripts/build-env.sh && #{script})],
      cd: dir,
      env: [{"ROOT", dir}, {"PE_BUILD_LOCAL", "off"} | env],
      stderr_to_stdout: true
    )
  end

  defp branch(dir), do: git!(dir, ["rev-parse", "--abbrev-ref", "HEAD"])

  test "a build at a sha on main returns the checkout to main when the tree is clean" do
    dir = repo()
    c1 = git!(dir, ["rev-parse", "main~1"])
    main = git!(dir, ["rev-parse", "main"])

    assert {_, 0} = sh(dir, ~s(pe_detach_at "$REF" && pe_reattach_main "$REF"), [{"REF", c1}])
    assert branch(dir) == "main"
    assert git!(dir, ["rev-parse", "HEAD"]) == main
    assert File.exists?(Path.join(dir, "lib/m.ex"))
  end

  test "a build at the main tip leaves the checkout on main" do
    dir = repo()
    main = git!(dir, ["rev-parse", "main"])

    assert {_, 0} = sh(dir, ~s(pe_detach_at "$REF" && pe_reattach_main "$REF"), [{"REF", main}])
    assert branch(dir) == "main"
  end

  test "a build at a sha that main does not contain stays detached and says why" do
    dir = repo()
    s1 = git!(dir, ["rev-parse", "side"])

    assert {out, 0} = sh(dir, ~s(pe_detach_at "$REF" && pe_reattach_main "$REF"), [{"REF", s1}])
    assert out =~ "no longer contains it"
    assert branch(dir) == "HEAD"
    assert git!(dir, ["rev-parse", "HEAD"]) == s1
  end

  test "a dirty tree stays detached at the built sha and keeps its edits" do
    dir = repo()
    c1 = git!(dir, ["rev-parse", "main~1"])
    assert {_, 0} = sh(dir, ~s(pe_detach_at "$REF"), [{"REF", c1}])
    File.write!(Path.join(dir, "lib/a.ex"), "edited\n")

    assert {out, 0} = sh(dir, ~s(pe_reattach_main "$REF"), [{"REF", c1}])
    assert out =~ "not clean"
    assert branch(dir) == "HEAD"
    assert git!(dir, ["rev-parse", "HEAD"]) == c1
    assert File.read!(Path.join(dir, "lib/a.ex")) == "edited\n"
  end

  test "deploy, restart and hot-reload re-attach the checkout on exit, after they detach it" do
    for s <- ~w(deploy.sh restart.sh hot-reload.sh) do
      src = File.read!(Path.expand("../../scripts/#{s}", __DIR__))
      [_, after_detach] = String.split(src, "pe_detach_at", parts: 2)
      assert after_detach =~ ~r/trap '[^']*pe_reattach_main/, s
    end
  end
end
