defmodule Polianka.Jcode.RealDaemonTest do
  @moduledoc """
  Step 19: the v2 adapter against a real jcode daemon on a private socket (JCODE_HOME, JCODE_TEST_SESSION=1
  via Daemon.launch_env). Skipped unless JCODE_BIN names the binary.
  """
  use ExUnit.Case, async: false
  alias Polianka.Jcode.Daemon
  alias Polianka.Jcode.Ping

  @bin System.get_env("JCODE_BIN")
  if is_nil(@bin), do: @moduletag(skip: "JCODE_BIN unset")

  @tag timeout: 120_000
  test "hello asks caps, daemon grants msg_ids and answers ready + ping" do
    dir = Path.join(System.tmp_dir!(), "s19-real-#{System.unique_integer([:positive])}")
    run = Path.join(dir, "run")
    home = Path.join(dir, "home")
    File.mkdir_p!(run)
    File.mkdir_p!(home)

    on_exit(fn ->
      stop(run)
      File.rm_rf(dir)
    end)

    assert {:ok, _} = Daemon.ensure(run: run, home: home, cwd: dir, jcode_bin: @bin, ping: true)
    assert Ping.run(run, 10_000) == :up

    {:ok, s} =
      :gen_tcp.connect(
        {:local, Daemon.paths(run).api},
        0,
        [:binary, active: false, packet: :line, buffer: 1_048_576],
        5000
      )

    hello = %{
      v: 1,
      id: 1,
      req: "hello",
      min_version: 1,
      max_version: 1,
      client: "polianka-elixir/test",
      caps_wanted: [
        "ready",
        "lifetime",
        "idempotent_create",
        "msg_ids",
        "tool_timeouts",
        "call_ids_v2",
        "wake_ack",
        "event_seq"
      ]
    }

    :ok = :gen_tcp.send(s, JSON.encode!(hello) <> "\n")
    {:ok, line} = :gen_tcp.recv(s, 0, 5000)
    ok = JSON.decode!(line)
    :gen_tcp.close(s)
    assert ok["ev"] == "hello_ok" or ok["type"] == "hello_ok" or Map.has_key?(ok, "granted")
    assert "msg_ids" in (ok["granted"] || [])
  end

  defp stop(run) do
    with {:ok, pid} <- File.read(Daemon.paths(run).pid), {n, _} <- Integer.parse(String.trim(pid)) do
      System.cmd("kill", [Integer.to_string(n)], stderr_to_stdout: true, env: [{"JCODE_BIN", nil}])
    end
  end
end
