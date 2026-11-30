defmodule Polianka.Tools.Worktree.ReflogReadTest do
  @moduledoc "`git reflog expire` and `git reflog delete` rewrite reflogs, so hub_git refuses them; reading a reflog stays allowed."
  use ExUnit.Case, async: true

  @moduletag timeout: 300_000
  alias Polianka.Tools.Worktree.GitTool

  test "reflog expire and delete are refused" do
    for bad <- [
          ["reflog", "expire", "--expire=now", "--all"],
          ["reflog", "delete", "HEAD@{1}"],
          ["-C", "x", "reflog", "expire"]
        ] do
      assert is_binary(GitTool.git_not_ro(bad)), inspect(bad)
    end
  end

  test "reading a reflog is allowed" do
    for ok <- [["reflog"], ["reflog", "-5"], ["reflog", "show", "HEAD"], ["reflog", "show", "--date=iso", "main"]] do
      assert GitTool.git_not_ro(ok) == nil, inspect(ok)
    end
  end
end
