defmodule Polianka.Tools.WorktreeDiffBaseTest do
  @moduledoc """
  hub_worktree diff `base` is a revision, never an option: `--output=<file>` wrote files and
  `--ext-diff` ran repo-configured commands as the hub.
  """
  use ExUnit.Case, async: false

  alias Polianka.Tools
  alias Polianka.Tools.Ctx
  alias Polianka.Worktrees

  @moduletag :tmp_dir
  # each diff runs git on NFS; under 8-BEAM load four diffs pass the 60 s ExUnit default
  @moduletag timeout: 180_000

  setup %{tmp_dir: root} do
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ~w(init -q -b main))
    git!(repo, ~w(config user.email t@t))
    git!(repo, ~w(config user.name t))
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ~w(add a.txt))
    git!(repo, ~w(commit -q -m init))
    start_supervised!(Worktrees)
    ctx = Ctx.build("s1", "t1", repo, "build", wt_root: root, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    assert {:ok, _} = wt(ctx, %{"op" => "create", "name" => "d1"})
    File.write!(Path.join([repo, "dev", "worktrees", "d1", "a.txt"]), "changed\n")
    {:ok, ctx: ctx, repo: repo, root: root}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}])
    String.trim(out)
  end

  defp wt(ctx, args), do: Tools.call(ctx, "hub_worktree", args)

  test "a base that looks like an option is refused and writes nothing", %{ctx: ctx, root: root} do
    out = Path.join(root, "pwned")

    for base <- ["--output=#{out}", "--ext-diff", "-O#{out}", "--output", "main\n--output=#{out}", ""] do
      assert {:error, e} = wt(ctx, %{"op" => "diff", "name" => "d1", "base" => base})
      assert e =~ "base", inspect(base)
      refute File.exists?(out)
    end
  end

  test "a base that names no commit is refused", %{ctx: ctx} do
    assert {:error, e} = wt(ctx, %{"op" => "diff", "name" => "d1", "base" => "no-such-branch"})
    assert e =~ "does not name a commit"
  end

  test "a branch name or sha is accepted and diffs against it", %{ctx: ctx, repo: repo} do
    sha = git!(repo, ~w(rev-parse HEAD))

    for base <- ["main", "HEAD", sha, nil] do
      args = %{"op" => "diff", "name" => "d1"} |> then(&if(base, do: Map.put(&1, "base", base), else: &1))
      assert {:ok, %{"text" => t}} = wt(ctx, args)
      assert t =~ "+changed", inspect(base)
    end
  end
end
