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

  test "fallback finds the newest nvm node bin" do
    home = Path.join(System.tmp_dir!(), "rp-#{System.unique_integer([:positive])}")
    for v <- ~w(v9.1.0 v25.9.0 v18.2.0), do: File.mkdir_p!(Path.join(home, ".nvm/versions/node/#{v}/bin"))
    assert Runner.fallback_path(home) |> String.split(":") |> hd() =~ "v25.9.0"
    File.rm_rf!(home)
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
