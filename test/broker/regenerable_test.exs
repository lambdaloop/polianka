defmodule Polianka.Broker.RegenerableTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  alias Polianka.Broker.Regenerable

  @env [
    {"GIT_AUTHOR_NAME", "t"},
    {"GIT_AUTHOR_EMAIL", "t@x"},
    {"GIT_COMMITTER_NAME", "t"},
    {"GIT_COMMITTER_EMAIL", "t@x"}
  ]

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, env: @env, stderr_to_stdout: true)
    out
  end

  defp ctx(extra \\ %{}), do: Map.merge(%{home: "/nonexistent-home", temp_dirs: [], roots: [], scratch: []}, extra)

  test "temp dirs, caches and build output need no approval" do
    assert Regenerable.reason(["/tmp/x/y"], %{home: "/h"}) == "temp dir"
    assert Regenerable.reason([Path.join(System.tmp_dir!(), "q")], %{home: "/h"}) == "temp dir"
    assert Regenerable.reason(["/h/.cache/pip"], ctx(%{home: "/h"})) == "cache"
    assert Regenerable.reason(["/some/proj/node_modules"], ctx()) == "build output"
    assert Regenerable.reason(["/some/proj/lib/__pycache__/x.pyc"], ctx()) == "build output"
  end

  test "the temp dir and the cache dir themselves, and ordinary data, are not regenerable" do
    refute Regenerable.reason(["/tmp"], %{home: "/h"})
    refute Regenerable.reason(["/h/.cache"], ctx(%{home: "/h"}))
    refute Regenerable.reason(["/h/projects/data"], ctx(%{home: "/h"}))
    refute Regenerable.reason([], ctx())
  end

  test "every path must qualify" do
    refute Regenerable.reason(["/tmp/a", "/h/projects/data"], ctx(%{home: "/h", temp_dirs: ["/tmp"]}))
  end

  test "_build, deps and target need their project marker", %{tmp_dir: tmp} do
    proj = Path.join(tmp, "proj")
    File.mkdir_p!(proj)
    refute Regenerable.reason([Path.join(proj, "deps")], ctx())
    File.write!(Path.join(proj, "mix.exs"), "")
    assert Regenerable.reason([Path.join(proj, "deps")], ctx()) == "build output"
    assert Regenerable.reason([Path.join(proj, "_build/dev")], ctx()) == "build output"
    refute Regenerable.reason([Path.join(proj, "target")], ctx())
    File.write!(Path.join(proj, "Cargo.toml"), "")
    assert Regenerable.reason([Path.join(proj, "target")], ctx()) == "build output"
  end

  test "the session's own scratch dir, not another session's", %{tmp_dir: tmp} do
    mine = Path.join(tmp, "topic/dev/sessions/me")
    other = Path.join(tmp, "topic/dev/sessions/other")
    c = ctx(%{scratch: [mine]})
    assert Regenerable.reason([Path.join(mine, "out")], c) == "session scratch dir"
    refute Regenerable.reason([other], c)
    refute Regenerable.reason([Path.dirname(mine)], c)
  end

  describe "worktrees" do
    setup %{tmp_dir: tmp} do
      origin = Path.join(tmp, "origin.git")
      File.mkdir_p!(origin)
      git!(origin, ["init", "-q", "--bare", "-b", "main"])
      repo = Path.join(tmp, "repo")
      File.mkdir_p!(repo)
      git!(repo, ["init", "-q", "-b", "main"])
      File.write!(Path.join(repo, "a.txt"), "a")
      git!(repo, ["add", "."])
      git!(repo, ["commit", "-q", "-m", "one"])
      git!(repo, ["remote", "add", "origin", origin])
      git!(repo, ["push", "-q", "origin", "main"])
      wt = Path.join(repo, "dev/worktrees/w1")
      git!(repo, ["worktree", "add", "-q", "-b", "feat", wt, "main"])
      git!(wt, ["push", "-q", "origin", "feat"])
      %{repo: repo, wt: wt}
    end

    test "clean and pushed: regenerable", %{repo: repo, wt: wt} do
      assert Regenerable.reason([wt], ctx(%{roots: [repo]})) == "clean, pushed worktree"
    end

    test "uncommitted work: not regenerable", %{repo: repo, wt: wt} do
      File.write!(Path.join(wt, "new.txt"), "x")
      refute Regenerable.reason([wt], ctx(%{roots: [repo]}))
    end

    test "an unpushed commit: not regenerable", %{repo: repo, wt: wt} do
      File.write!(Path.join(wt, "b.txt"), "b")
      git!(wt, ["add", "."])
      git!(wt, ["commit", "-q", "-m", "two"])
      refute Regenerable.reason([wt], ctx(%{roots: [repo]}))
    end

    test "a repo the session may not write: not regenerable", %{wt: wt, tmp_dir: tmp} do
      refute Regenerable.reason([wt], ctx(%{roots: [Path.join(tmp, "elsewhere")]}))
    end

    test "a worktree that is already gone is regenerable", %{repo: repo} do
      gone = Path.join(repo, "dev/worktrees/never")
      assert Regenerable.reason([gone], ctx(%{roots: [repo]})) == "worktree (already gone)"
    end
  end
end
