defmodule Polianka.Actions.LandedUnresolvedTest do
  use ExUnit.Case, async: true

  alias Polianka.Actions.Landed

  test "B159: a ref that resolves in no known repo is refused, not shipped" do
    git = fn _repo, _args -> {"", 128} end
    assert {:refused, msg} = Landed.landed_check(git, ["/a", "/b"], "deadbeef")
    assert msg =~ "does not resolve"
  end

  test "B159: a ref that resolves and is an ancestor of main passes" do
    git = fn
      _repo, ["rev-parse", "--verify", "-q", "refs/heads/main"] -> {"x\n", 0}
      _repo, ["rev-parse" | _] -> {"abc123\n", 0}
      _repo, ["merge-base" | _] -> {"", 0}
      _repo, _ -> {"", 1}
    end

    assert Landed.landed_check(git, ["/a"], "abc123") == :ok
  end
end
