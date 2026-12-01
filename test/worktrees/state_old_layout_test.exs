defmodule Polianka.Worktrees.StateOldLayoutTest do
  use ExUnit.Case, async: true

  alias Polianka.Worktrees.State

  @gone "/nonexistent-polianka-test/var/worktrees/lane-x"
  @legacy %{path: @gone, branch: "pe/s1", prunable: false}
  @first %{path: "/nonexistent-polianka-test/dev/worktrees/a", branch: "polianka/wt/t1/a", prunable: false}

  test "a legacy row takes its presence from the snapshot map, without a stat" do
    [row] = State.old_layout("/repo", [@legacy, @first], %{@gone => true})
    assert row["present"] == true
    assert row["state"] == "old_layout"
  end

  test "a legacy path missing from the map is checked on disk" do
    [row] = State.old_layout("/repo", [@legacy])
    assert row["present"] == false
  end

  test "first-layout trees are not listed as old layout" do
    assert State.old_layout("/repo", [@first], %{}) == []
  end
end
