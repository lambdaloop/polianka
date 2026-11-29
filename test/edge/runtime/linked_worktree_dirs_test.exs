defmodule Polianka.Edge.Runtime.LinkedWorktreeDirsTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime.Launch

  @moduletag :tmp_dir

  test "a topic folder that is a linked worktree (its .git is a file) still gets a writable dev/worktrees", %{
    tmp_dir: dir
  } do
    plain = Path.join(dir, "plain")
    linked = Path.join(dir, "linked")
    File.mkdir_p!(Path.join(plain, ".git"))
    File.mkdir_p!(linked)
    File.write!(Path.join(linked, ".git"), "gitdir: #{dir}/elsewhere\n")

    dirs = Launch.worktree_dirs(%{"write" => true}, linked, nil, plain)
    assert Enum.any?(dirs, &String.starts_with?(&1, linked))
    assert Enum.any?(dirs, &String.starts_with?(&1, plain))
    assert Launch.worktree_dirs(%{"write" => false}, linked, nil, plain) == []
    assert Launch.worktree_dirs(%{"write" => true}, Path.join(dir, "none"), nil, nil) == []
  end
end
