defmodule Polianka.Scripts.LandsScriptTest do
  @moduledoc "scripts/lands.py: each worktree's land state, the chat-load-fast case reads STALE."
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  @env [
    {"GIT_AUTHOR_NAME", "t"},
    {"GIT_AUTHOR_EMAIL", "t@example.com"},
    {"GIT_COMMITTER_NAME", "t"},
    {"GIT_COMMITTER_EMAIL", "t@example.com"}
  ]
  @script Path.expand("../../scripts/lands.py", __DIR__)

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-c", "commit.gpgsign=false", "-C", dir | args], stderr_to_stdout: true, env: @env)
    String.trim(out)
  end

  defp worktree(main, name, file) do
    wt = Path.join(main, "dev/worktrees/#{name}")
    git!(main, ["worktree", "add", "-q", "-b", "polianka/wt/t1/#{name}", wt])
    File.write!(Path.join(wt, file), "x\n")
    git!(wt, ["add", file])
    git!(wt, ["commit", "-q", "-m", name])
    wt
  end

  defp stamp(wt, commit, result \\ "PASS") do
    File.mkdir_p!(Path.join(wt, "tmp"))
    File.write!(Path.join(wt, "tmp/gate-stamp.json"), Jason.encode!(%{"commit" => commit, "result" => result}))
  end

  defp lands(main) do
    {out, 0} = System.cmd("python3", [@script, "--repo", main, "--json"], stderr_to_stdout: true, env: @env)
    out |> Jason.decode!() |> Map.new(&{&1["worktree"], &1})
  end

  test "every worktree reads its state: stamped, STALE after main moved, landed, no stamp, dirty", %{tmp_dir: tmp} do
    main = Path.join(tmp, "main")
    File.mkdir_p!(main)
    git!(main, ["init", "-q", "-b", "main"])
    File.write!(Path.join(main, "a.txt"), "a\n")
    git!(main, ["add", "."])
    git!(main, ["commit", "-q", "-m", "init"])

    ready = worktree(main, "ready", "r.txt")
    stale = worktree(main, "stale", "s.txt")
    _bare = worktree(main, "bare", "n.txt")
    messy = worktree(main, "messy", "m.txt")
    done = worktree(main, "done", "d.txt")

    for wt <- [ready, stale, done], do: stamp(wt, git!(wt, ["rev-parse", "HEAD"]))
    stamp(messy, git!(messy, ["rev-parse", "HEAD"]))
    File.write!(Path.join(messy, "m.txt"), "changed\n")

    # `done` lands first (a fast-forward), so main moves under `ready` and `stale`
    git!(main, ["merge", "-q", "--ff-only", "polianka/wt/t1/done"])
    git!(main, ["merge-base", "--is-ancestor", "polianka/wt/t1/done", "HEAD"])

    rows = lands(main)
    assert rows["done"]["state"] == "landed"
    assert rows["ready"]["state"] == "STALE"
    assert rows["stale"]["state"] == "STALE"
    assert rows["bare"]["state"] == "no stamp"
    assert rows["messy"]["state"] == "dirty"
    assert rows["stale"]["stamped"] == rows["stale"]["tip"]
    assert rows["stale"]["main"] == String.slice(git!(main, ["rev-parse", "HEAD"]), 0, 10)
    assert rows["stale"]["stamp_age"] =~ ~r/^\d+s$/

    # the stamp names the tip and main is behind it: ready to merge
    fresh = worktree(main, "fresh", "f.txt")
    git!(fresh, ["rebase", "-q", "main"])
    stamp(fresh, git!(fresh, ["rev-parse", "HEAD"]))
    assert lands(main)["fresh"]["state"] == "stamped"

    {table, 0} = System.cmd("python3", [@script, "--repo", main], stderr_to_stdout: true, env: @env)
    assert table =~ "STALE" and table =~ "landed"
  end
end
