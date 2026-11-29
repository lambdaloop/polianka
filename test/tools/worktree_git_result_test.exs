defmodule Polianka.Tools.WorktreeGitResultTest do
  # Regression: hub_git commit/land/merge must return the real result or the real error,
  # never an empty message, both on the sync path and on the async wake path.
  use ExUnit.Case, async: false

  # hub_git commit and land run git on NFS; under 8-BEAM load a land passes the 60 s ExUnit default
  @moduletag timeout: 180_000

  alias Polianka.Session.Server
  alias Polianka.Tools
  alias Polianka.Tools.{Ctx, Worktree}
  alias Polianka.Worktrees

  setup do
    root =
      Path.join(System.tmp_dir!(), "wtgr_#{System.unique_integer([:positive])}") |> Path.expand()

    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))
    start_supervised!(Worktrees)
    on_exit(fn -> File.rm_rf(root) end)
    # the 10 s default reply budget flips a slow land to "still running" under load: sync tests need none
    mgr = Ctx.build("m", "t1", repo, "manager", wt_root: root, budget_ms: 120_000)
    {:ok, root: root, repo: repo, mgr: mgr}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)
  defp tree(repo, name), do: Path.join([repo, "dev", "worktrees", name])

  test "git failures explain themselves: stderr, exit status, lock wait, timeout" do
    assert Worktree.detail({:exit, 128, "fatal: bad object\n"}) == "fatal: bad object"
    assert Worktree.detail({:exit, 1, ""}) == "git exited with status 1 and printed nothing"
    assert Worktree.detail({:exit, 1, "  \n"}) == "git exited with status 1 and printed nothing"
    assert Worktree.detail(:timeout) == "timed out"
    assert Worktree.detail(:lock_timeout) =~ "lock"
    assert Worktree.detail(:weird) == "git failed: :weird"
  end

  test "an async tool result wakes the session with its output or its real error" do
    assert Server.wake_text("h_1", {:error, "hub_git: unknown_ref: into"}) ==
             "[polianka] h_1 failed: hub_git: unknown_ref: into"

    assert Server.wake_text("h_2", {:error, nil}) == "[polianka] h_2 failed: nil"

    assert Server.wake_text("h_3", {:ok, %{"text" => "Committed abc1234567"}}) ==
             "[polianka] h_3 finished: Committed abc1234567"

    assert Server.wake_text("h_4", {:ok, %{"text" => ""}}) ==
             "[polianka] h_4 finished: (no output)"

    assert Server.wake_text("h_5", nil) =~ "failed: unexpected tool result nil"
  end

  test "hub_git commit returns the new sha, and says so when there is nothing to commit", %{
    repo: repo,
    mgr: mgr
  } do
    {:ok, _} = wt(mgr, %{"op" => "create", "name" => "c1"})
    path = tree(repo, "c1")
    File.write!(Path.join(path, "a.txt"), "changed\n")

    assert {:ok, %{"text" => t}} =
             Tools.call(mgr, "hub_git", %{
               "op" => "commit",
               "worktree" => "c1",
               "message" => "change a"
             })

    assert t =~ "Committed"
    assert t =~ String.slice(git!(path, ~w(rev-parse HEAD)), 0, 10)
    assert git!(path, ~w(log -1 --format=%s)) == "change a"

    assert {:ok, %{"text" => again}} =
             Tools.call(mgr, "hub_git", %{
               "op" => "commit",
               "worktree" => "c1",
               "message" => "again"
             })

    assert again =~ "Nothing to commit"
  end

  @tag timeout: 180_000
  test "hub_git land: a clean tree lands, and a second change to the same line is a conflict error",
       %{repo: repo, mgr: mgr} do
    for {name, text} <- [{"l1", "one\n"}, {"l2", "two\n"}] do
      {:ok, _} = wt(mgr, %{"op" => "create", "name" => name})
      File.write!(Path.join(tree(repo, name), "a.txt"), text)

      assert {:ok, _} =
               Tools.call(mgr, "hub_git", %{
                 "op" => "commit",
                 "worktree" => name,
                 "message" => "edit a in #{name}"
               })
    end

    git!(repo, ~w(checkout -q --detach))

    assert {:ok, %{"text" => l1}} =
             Tools.call(mgr, "hub_git", %{"op" => "land", "worktree" => "l1", "tests" => "t"})

    assert l1 =~ "Landed l1 on main"

    assert {:error, e} =
             Tools.call(mgr, "hub_git", %{"op" => "land", "worktree" => "l2", "tests" => "t"})

    assert e =~ "conflict"
    assert git!(repo, ~w(show main:a.txt)) == "one"
  end

  test "hub_git merge: a clean merge succeeds, a conflicting one is an error, a wrong branch name is an error",
       %{repo: repo, mgr: mgr} do
    git!(repo, ~w(checkout -q -b side))
    File.write!(Path.join(repo, "a.txt"), "side\n")
    git!(repo, ~w(commit -q -am side))
    git!(repo, ~w(checkout -q main))
    git!(repo, ~w(branch ok))

    assert {:ok, %{"text" => t}} =
             Tools.call(mgr, "hub_git", %{
               "op" => "merge",
               "from" => "side",
               "into" => "ok",
               "tests" => "t"
             })

    assert t =~ "Merged side into ok"

    git!(repo, ~w(checkout -q -b feat main))
    File.write!(Path.join(repo, "a.txt"), "feat\n")
    git!(repo, ~w(commit -q -am feat))
    git!(repo, ~w(checkout -q main))

    assert {:error, c} =
             Tools.call(mgr, "hub_git", %{
               "op" => "merge",
               "from" => "side",
               "into" => "feat",
               "tests" => "t"
             })

    assert c =~ "conflict"

    assert {:error, w} =
             Tools.call(mgr, "hub_git", %{
               "op" => "merge",
               "from" => "nope",
               "into" => "feat",
               "tests" => "t"
             })

    assert w =~ "unknown_ref"

    assert {:error, w2} =
             Tools.call(mgr, "hub_git", %{
               "op" => "merge",
               "from" => "main",
               "into" => "nope",
               "tests" => "t"
             })

    assert w2 =~ "unknown_ref"
  end

  test "a failed async hub_git call wakes the session with the real error, not an empty message",
       %{repo: repo, root: root} do
    me = self()

    ctx =
      Ctx.build("m", "t1", repo, "manager",
        wt_root: root,
        budget_ms: 0,
        wake: fn h, r -> send(me, {:wake, h, r}) end
      )

    assert {:ok, %{"text" => pending}} =
             Tools.call(ctx, "hub_git", %{
               "op" => "merge",
               "from" => "nope",
               "into" => "main",
               "tests" => "t"
             })

    assert pending =~ "still running"
    assert_receive {:wake, handle, r}, 120_000
    text = Server.wake_text(handle, r)
    assert text =~ "failed: "
    assert text =~ "unknown_ref"
  end
end
