defmodule Polianka.Tools.Files.StoreGitTimeoutTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools.Files.Store

  @tag :tmp_dir
  test "B134: a git command that hangs is killed at the git timeout instead of blocking the caller", %{tmp_dir: dir} do
    Polianka.Config.put_test(:git_default_ms, 300)
    t0 = System.monotonic_time(:millisecond)
    r = Store.git(dir, ["-c", "alias.slow=!sleep 30", "slow"])
    assert r.code == 124 and r.stdout =~ "timed out"
    assert System.monotonic_time(:millisecond) - t0 < 10_000
  end

  @tag :tmp_dir
  test "git with input and a plain git call still work", %{tmp_dir: dir} do
    assert %{code: 0} = Store.git(dir, ["init", "-q"])
    assert %{code: 0, stdout: out} = Store.git(dir, ["hash-object", "--stdin"], "hello\n")
    assert String.trim(out) =~ ~r/^[0-9a-f]{40}$/
  end
end
