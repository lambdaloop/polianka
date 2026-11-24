defmodule Polianka.Sandbox.RelativeGrantTest do
  use ExUnit.Case, async: true
  alias Polianka.Sandbox

  @moduletag :tmp_dir

  test "access-v2-fix: a relative grant resolves against the checkout, not a session folder", %{tmp_dir: dir} do
    fs = Sandbox.real_fs()
    repo = Path.join(dir, "repo")
    wt = Path.join(dir, "wt")
    folder = Path.join(repo, "dev/sessions/s1")
    for d <- [Path.join(repo, "lib"), Path.join(repo, ".git"), Path.join(wt, "lib"), folder], do: File.mkdir_p!(d)
    File.write!(Path.join(wt, ".git"), "gitdir: x")
    # a worktree root is the base (its own copy of lib/)
    assert Sandbox.bind_of("lib", repo, fs, wt) == Path.join(wt, "lib")
    # a plain subdirectory (session folder) is not: lib/ is the repo's
    assert Sandbox.bind_of("lib", repo, fs, folder) == Path.join(repo, "lib")
    assert Sandbox.bind_of("lib/**", repo, fs, folder) == Path.join(repo, "lib")
    assert Sandbox.bind_of("lib", repo, fs, nil) == Path.join(repo, "lib")
    assert Sandbox.bind_of("lib", repo, fs, repo) == Path.join(repo, "lib")
  end
end
