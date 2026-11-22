defmodule Polianka.Broker.GrantKeyGitTest do
  # PE_GIT_BIN is process-global: run alone
  use ExUnit.Case, async: false
  alias Polianka.Broker

  test "a hung git falls back to the repo path within the timeout (audit R5)" do
    dir = Path.join(System.tmp_dir!(), "pe_bgit_#{System.unique_integer([:positive])}_#{System.pid()}")
    File.mkdir_p!(dir)
    fake = Path.join(dir, "git")
    File.write!(fake, "#!/bin/sh\nexec sleep 30\n")
    File.chmod!(fake, 0o755)
    Application.put_env(:polianka, :broker_git_ms, 200)
    System.put_env("PE_GIT_BIN", fake)

    on_exit(fn ->
      System.delete_env("PE_GIT_BIN")
      Application.delete_env(:polianka, :broker_git_ms)
      File.rm_rf!(dir)
    end)

    t0 = System.monotonic_time(:millisecond)
    assert Broker.grant_key(%{"class" => "publish", "argv" => ["git", "push", "origin"], "cwd" => dir}) == dir
    assert System.monotonic_time(:millisecond) - t0 < 10_000
  end

  test "a real repo resolves the remote url" do
    dir = Path.join(System.tmp_dir!(), "pe_bgit_#{System.unique_integer([:positive])}_#{System.pid()}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {_, 0} = System.cmd("git", ["-C", dir, "init", "-q"])
    {_, 0} = System.cmd("git", ["-C", dir, "remote", "add", "origin", "https://example.invalid/r.git"])
    assert Broker.grant_key(%{"class" => "publish", "argv" => ["git", "push"], "cwd" => dir}) == "https://example.invalid/r.git"
  end
end
