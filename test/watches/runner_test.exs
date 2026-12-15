defmodule Polianka.Watches.RunnerTest do
  use ExUnit.Case, async: true

  alias Polianka.Watches.Runner

  test "a check whose working dir is gone fails with that path instead of running from HOME" do
    gone = Path.join(System.tmp_dir!(), "watch-cwd-gone-#{System.unique_integer([:positive])}")

    r = Runner.run("echo ran-here", gone, 5_000, [])

    assert r.error
    assert r.exit == nil
    assert r.stdout == ""
    assert r.stderr =~ gone
  end

  test "a spawn that fails on a pruned MuonTrap says the node must restart, with the path" do
    msg =
      "Erlang error: {:enoent, ~c\"/nvme1/karashchukl/polianka-build/elixir/releases/605ea326/lib/muontrap-1.0.0/priv/muontrap\"}"

    text = Runner.spawn_error_text(msg, "timeout", "/home/u")

    assert text =~ "/nvme1/karashchukl/polianka-build/elixir/releases/605ea326/lib/muontrap-1.0.0/priv/muontrap"
    assert text =~ "restart the node"
    assert text =~ "working dir /home/u"
  end

  test "a bare enoent names the program and working dir, without claiming a restart" do
    text = Runner.spawn_error_text("Erlang error: :enoent", "/usr/bin/timeout", "/home/u")

    assert text ==
             "watch check could not start: Erlang error: :enoent; program /usr/bin/timeout, working dir /home/u"
  end

  test "other spawn errors pass through unchanged" do
    assert Runner.spawn_error_text("Erlang error: :eacces", "timeout", "/home/u") == "Erlang error: :eacces"
  end
end
