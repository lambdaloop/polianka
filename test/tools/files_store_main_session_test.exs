defmodule Polianka.Tools.Files.StoreMainSessionDirTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.Files.{BuildError, Store}

  @moduletag :tmp_dir

  test "a session in a worktree may hand hub tools files from its folder in the main checkout", %{tmp_dir: dir} do
    tree = Path.join([dir, "dev", "worktrees", "w1"])
    mine = Path.join([dir, "dev", "sessions", "s1"])
    other = Path.join([dir, "dev", "sessions", "s2"])
    for d <- [tree, mine, other], do: File.mkdir_p!(d)
    File.write!(Path.join(mine, "a.diff"), "x")
    File.write!(Path.join(other, "a.diff"), "x")

    ctx = %{session_id: "s1", topic: "t1", cwd: tree}
    assert Store.contained!(ctx, Path.join(mine, "a.diff"), "diff") =~ "a.diff"
    assert_raise BuildError, fn -> Store.contained!(ctx, Path.join(other, "a.diff"), "diff") end
    assert_raise BuildError, fn -> Store.contained!(ctx, Path.join(dir, "etc-passwd"), "diff") end
  end
end
