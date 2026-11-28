defmodule Polianka.Sandbox.SiblingRepoSessionTest do
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime.Launch

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    Polianka.Config.put_test(:sandbox, true)
    on_exit(fn -> Polianka.Config.put_test(:sandbox, nil) end)

    topic_repo = Path.join(tmp, "topicrepo")
    sib = Path.join(tmp, "sibling")
    for r <- [topic_repo, sib], do: File.mkdir_p!(Path.join(r, ".git"))
    tree = Path.join(sib, "dev/worktrees/w1")
    File.mkdir_p!(tree)
    %{topic_repo: topic_repo, sib: sib, tree: tree, tmp: tmp}
  end

  test "a build session in a sibling repo gets that repo's git dirs and worktree dir, not only the topic repo's", ctx do
    s = %{
      "id" => "s1",
      "topic" => "t_sib",
      "role" => "build",
      "name" => "w1",
      "cwd" => ctx.tree,
      "repo" => ctx.sib
    }

    base = [home: Path.join(ctx.tmp, "home"), run: Path.join(ctx.tmp, "run")]
    opts = Launch.sandbox_opts([repo: ctx.topic_repo], s, base, ctx.topic_repo)

    assert ctx.sib in opts[:git_repos]
    assert Path.join(ctx.sib, "dev/worktrees") in opts[:worktree_dirs]
    assert Path.join(ctx.topic_repo, "dev/worktrees") in opts[:worktree_dirs]
  end

  test "a session of the topic repo itself is unchanged", ctx do
    s = %{"id" => "s2", "topic" => "t_sib", "role" => "build", "name" => "w2", "cwd" => ctx.topic_repo}
    base = [home: Path.join(ctx.tmp, "home"), run: Path.join(ctx.tmp, "run")]
    opts = Launch.sandbox_opts([repo: ctx.topic_repo], s, base, ctx.topic_repo)
    assert opts[:git_repos] == [ctx.topic_repo]
    assert opts[:worktree_dirs] == [Path.join(ctx.topic_repo, "dev/worktrees")]
  end
end
