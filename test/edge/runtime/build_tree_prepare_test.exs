defmodule Polianka.Edge.Runtime.BuildTreePrepareTest do
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Worktrees.Git

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    old = System.get_env("PE_BUILD_LOCAL")
    System.put_env("PE_BUILD_LOCAL", Path.join(tmp, "nvme/polianka-build/x"))

    on_exit(fn ->
      if old, do: System.put_env("PE_BUILD_LOCAL", old), else: System.delete_env("PE_BUILD_LOCAL")
    end)

    repo = Path.join(tmp, "repo")
    File.mkdir_p!(Path.join(repo, "deps/foo"))
    File.write!(Path.join(repo, "mix.exs"), "defmodule X do\nend\n")
    git!(repo, ~w(init -q -b main))
    File.write!(Path.join(repo, ".gitignore"), "deps\n_build\n")
    git!(repo, ~w(add .gitignore mix.exs))
    git!(repo, ~w(commit -q -m init))
    %{repo: repo, tmp: tmp}
  end

  defp git!(dir, args) do
    env = [
      {"GIT_TERMINAL_PROMPT", "0"},
      {"GIT_AUTHOR_NAME", "t"},
      {"GIT_AUTHOR_EMAIL", "t@t"},
      {"GIT_COMMITTER_NAME", "t"},
      {"GIT_COMMITTER_EMAIL", "t@t"}
    ]

    {_, 0} = System.cmd("git", args, cd: dir, env: env, stderr_to_stdout: true)
  end

  defp worktree_fn(_repo) do
    fn repo, dest, branch ->
      File.mkdir_p!(Path.dirname(dest))
      git!(repo, ["worktree", "add", "-q", "-b", branch, dest])
      {:ok, dest}
    end
  end

  test "a build session's tree made at launch gets the deps link and a node-local _build", ctx do
    s = %{"id" => "s1", "name" => "w1", "topic" => "t_prep", "role" => "build"}
    assert {:ok, p} = Launch.build_tree([worktree_fn: nil, worktree: worktree_fn(ctx.repo)], ctx.repo, s)

    assert {:ok, dep} = File.read_link(Path.join(p, "deps"))
    assert dep == Path.join(ctx.repo, "deps")

    assert {:ok, build} = File.read_link(Path.join(p, "_build"))
    assert build == Path.join([ctx.tmp, "nvme/polianka-build/trees/repo/t_prep/w1/_build"])
    assert File.dir?(build)
  end

  test "a failure while preparing the tree does not fail the launch", ctx do
    s = %{"id" => "s2", "name" => "w2", "topic" => "t_prep", "role" => "build"}
    boom = fn _, _, _, _ -> raise "boom" end

    assert {:ok, _p} =
             Launch.build_tree([worktree: worktree_fn(ctx.repo), prepare_tree: boom], ctx.repo, s)
  end

  test "B235: two spawns asking for the same tree name get different trees", ctx do
    slow = fn repo, dest, branch ->
      Process.sleep(150)
      worktree_fn(repo).(repo, dest, branch)
    end

    mk = fn id ->
      s = %{"id" => id, "name" => "same", "topic" => "t_prep", "role" => "build"}
      Task.async(fn -> Launch.build_tree([worktree: slow, prepare_tree: fn _, _, _, _ -> :ok end], ctx.repo, s) end)
    end

    a = mk.("sa")
    b = mk.("sb")
    assert {:ok, pa} = Task.await(a, 30_000)
    assert {:ok, pb} = Task.await(b, 30_000)
    assert pa != pb
    assert Git.owner(pa) != Git.owner(pb)
  end

  test "B235: a launch that cannot get the tree-name lock fails as busy instead of building unlocked", ctx do
    s = %{"id" => "sl", "name" => "locked", "topic" => "t_prep", "role" => "build"}
    me = self()

    holder =
      spawn_link(fn ->
        :global.trans({{:build_tree, ctx.repo, "locked"}, self()}, fn ->
          send(me, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :held, 5_000
    made = fn _, _, _ -> flunk("must not build without the lock") end

    assert {:error, "busy" <> _} =
             Launch.build_tree(
               [worktree: made, tree_lock_retries: 1, prepare_tree: fn _, _, _, _ -> :ok end],
               ctx.repo,
               s
             )

    send(holder, :release)
  end
end
