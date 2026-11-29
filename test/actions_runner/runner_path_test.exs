defmodule Polianka.Actions.RunnerPathTest do
  use ExUnit.Case, async: true
  alias Polianka.Actions.Runner

  test "the action env keeps the service PATH and adds the user's login dirs (node/npm)" do
    env = Runner.runner_env(%{"PATH" => "/svc/bin:/usr/bin"}, 0, fn _ -> false end)
    parts = String.split(env["PATH"], ":")
    assert Enum.take(parts, 2) == ["/svc/bin", "/usr/bin"]
    assert Enum.all?(String.split(Runner.login_path(), ":", trim: true), &(&1 in parts))
  end

  test "merge keeps order and drops duplicates" do
    assert Runner.merge_path("/a:/b", "/b:/c:/a:/d") == "/a:/b:/c:/d"
    assert Runner.merge_path(nil, "/c") == "/c"
  end

  test "the child PATH keeps the hub's entries first, then the login shell's dirs" do
    home = tmp_home()
    p = Runner.child_path_for("/rel/bin:/usr/bin", "/usr/bin:/u/.nvm/versions/node/v25/bin", home)
    assert String.split(p, ":") == ["/rel/bin", "/usr/bin", "/u/.nvm/versions/node/v25/bin"]
  end

  test "the child PATH adds the user's ~/.local/bin and ~/.cargo/bin when the login shell lacks them" do
    home = tmp_home()
    for d <- [".local/bin", ".cargo/bin", ".pixi/bin"], do: File.mkdir_p!(Path.join(home, d))
    parts = Runner.child_path_for("/usr/bin:/bin", "/usr/bin", home) |> String.split(":")
    assert Enum.take(parts, 2) == ["/usr/bin", "/bin"]
    assert Path.join(home, ".local/bin") in parts and Path.join(home, ".cargo/bin") in parts
    assert Path.join(home, ".pixi/bin") in parts
    File.rm_rf(home)
  end

  test "when the login shell cannot be read, the user's dirs follow the hub's PATH" do
    home = tmp_home()
    for d <- [".local/bin", ".cargo/bin"], do: File.mkdir_p!(Path.join(home, d))
    parts = Runner.child_path_for("/usr/bin", nil, home) |> String.split(":")
    assert hd(parts) == "/usr/bin"
    assert Path.join(home, ".local/bin") in parts and Path.join(home, ".cargo/bin") in parts
    File.rm_rf(home)
  end

  defp tmp_home, do: Path.join(System.tmp_dir!(), "cp-#{System.unique_integer([:positive])}")

  test "fallback finds the newest nvm node bin" do
    home = Path.join(System.tmp_dir!(), "rp-#{System.unique_integer([:positive])}")
    for v <- ~w(v9.1.0 v25.9.0 v18.2.0), do: File.mkdir_p!(Path.join(home, ".nvm/versions/node/#{v}/bin"))
    assert Runner.fallback_path(home) |> String.split(":") |> hd() =~ "v25.9.0"
    File.rm_rf(home)
  end

  test "npm resolves on the action PATH when node is installed for the user" do
    env = Runner.runner_env(%{"PATH" => "/usr/bin:/bin"}, 0, fn _ -> false end)
    nvm = Path.wildcard(Path.join(System.user_home!(), ".nvm/versions/node/*/bin/npm"))

    if nvm != [] do
      {out, 0} = System.cmd("sh", ["-c", "command -v npm && npm --version"], env: [{"PATH", env["PATH"]}])
      assert out =~ "npm"
    end
  end
end
