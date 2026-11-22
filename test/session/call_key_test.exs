defmodule Polianka.Session.CallKeyTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server
  alias Polianka.Jcode.Daemon

  setup do
    run = Path.join(System.tmp_dir!(), "pe-callkey-#{System.unique_integer([:positive])}")
    File.mkdir_p!(run)
    on_exit(fn -> File.rm_rf(run) end)
    %{run: run}
  end

  test "a call id repeated by a fresh daemon gets a new idempotency key", %{run: run} do
    d = %{jsid: "session_x", id: "s_1", run: run}
    File.write!(Daemon.paths(run).pid, "111 5000")
    k1 = Server.call_key(d, "sdk-2")
    assert k1 == Server.call_key(d, "sdk-2")
    File.write!(Daemon.paths(run).pid, "222 9000")
    k2 = Server.call_key(d, "sdk-2")
    refute k1 == k2
    assert k1 =~ "session_x/111-5000/sdk-2"
  end

  test "no pid file still yields a key", %{run: run} do
    assert Server.call_key(%{jsid: "j", run: run}, "sdk-1") == "j/nd/sdk-1"
  end
end
