defmodule Mix.Tasks.Lint.CommentsTest do
  use ExUnit.Case, async: true
  alias Mix.Tasks.Lint.Comments

  test "provenance comments are hits" do
    for l <- [
          "  # ported from TS abc1234",
          "# G12 fix",
          "x = 1 # (Lili, 24 Nov)",
          "# 2026-11-25 added",
          "# access-v2-fix",
          "# see r_01abcdef"
        ] do
      assert Comments.hit?(l), l
    end
  end

  test "plain comments and code are not hits" do
    for l <- ["  # why this retries", "x = \"#{1} G12\"", "y = \"2026-11-25\"", "# the C interface"] do
      refute Comments.hit?(l), l
    end
  end
end
