defmodule Polianka.Sandbox.BuildDirBindTest do
  use ExUnit.Case, async: false

  alias Polianka.Sandbox.Session

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    old = System.get_env("PE_BUILD_LOCAL")
    System.put_env("PE_BUILD_LOCAL", Path.join(tmp, "nvme/polianka-build/x"))

    on_exit(fn ->
      if old, do: System.put_env("PE_BUILD_LOCAL", old), else: System.delete_env("PE_BUILD_LOCAL")
    end)

    repo = Path.join(tmp, "myrepo")
    File.mkdir_p!(Path.join(repo, ".git"))
    %{repo: repo, tmp: tmp}
  end

  defp input(ctx, topic) do
    Session.input(
      id: "s9",
      access: %{},
      repo: ctx.repo,
      cwd: ctx.repo,
      run: Path.join(ctx.tmp, "run"),
      landlock: nil,
      worktree_dirs: [Path.join(ctx.repo, "dev/worktrees")],
      worktree_topic: topic
    )
  end

  test "the topic's build dir is created and writable at launch, so later trees' _build links work", ctx do
    inp = input(ctx, "t_one")
    build = Path.join([ctx.tmp, "nvme/polianka-build/trees/myrepo/t_one"])
    assert File.dir?(build)
    assert build in inp.access["write"]
    # only this topic's dir, not the build root nor another topic's
    refute Path.join(ctx.tmp, "nvme/polianka-build/trees") in inp.access["write"]
    refute Path.join([ctx.tmp, "nvme/polianka-build/trees/myrepo/t_two"]) in inp.access["write"]
  end

  test "no build dir without a topic, and none when the host has no node-local build disk", ctx do
    inp = input(ctx, nil)
    refute Enum.any?(inp.access["write"], &String.contains?(&1, "polianka-build"))

    System.put_env("PE_BUILD_LOCAL", "off")
    inp = input(ctx, "t_one")
    refute Enum.any?(inp.access["write"], &String.contains?(&1, "polianka-build"))
  end
end
