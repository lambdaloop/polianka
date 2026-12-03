defmodule Polianka.Scripts.PoliankaMigrateTest do
  # bin/polianka-migrate runs Polianka.Migrate.CLI.main in the node through rpc, streams its lines and exits with the
  # code from the node's last line.
  use ExUnit.Case, async: true

  @script Path.expand("bin/polianka-migrate")

  setup do
    base = Path.join(System.tmp_dir!(), "pe-migrate-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(base, "bin"))
    File.cp!(@script, Path.join(base, "bin/polianka-migrate"))
    File.chmod!(Path.join(base, "bin/polianka-migrate"), 0o755)
    log = Path.join(base, "rpc.log")

    # the fake release prints what it was asked and the lines a node would stream
    File.write!(Path.join(base, "rel"), """
    #!/usr/bin/env bash
    printf '%s\\n' "$*" >"$FAKE_LOG"
    echo "line one"
    echo "line two"
    echo "@@exit ${FAKE_EXIT:-0}"
    """)

    File.chmod!(Path.join(base, "rel"), 0o755)
    on_exit(fn -> File.rm_rf(base) end)

    env = [
      {"POLIANKA_RELEASE", Path.join(base, "rel")},
      {"RELEASE_COOKIE", "x"},
      {"FAKE_LOG", log},
      {"POLIANKA_TOPIC", nil},
      {"POLIANKA_SESSION", nil}
    ]

    {:ok, base: base, log: log, env: env, bin: Path.join(base, "bin/polianka-migrate")}
  end

  defp run(c, args, extra \\ []),
    do: System.cmd(c.bin, args, env: c.env ++ extra, stderr_to_stdout: true)

  defp request(c) do
    [_, b64] = Regex.run(~r/main\("([^"]+)"\)/, File.read!(c.log))
    b64 |> Base.decode64!() |> JSON.decode!()
  end

  test "the node's lines stream through and the exit code comes from its marker", c do
    assert {"line one\nline two\n", 0} = run(c, ["status"])
    assert {_, 3} = run(c, ["window"], [{"FAKE_EXIT", "3"}])
  end

  test "the request carries argv, the caller pid and the topic markers", c do
    assert {_, 0} = run(c, ["window", "--dry-run", "--wait", "5m"], [{"POLIANKA_TOPIC", "t_x"}])
    req = request(c)
    assert req["argv"] == ["window", "--dry-run", "--wait", "5m"]
    assert req["env"] == %{"POLIANKA_TOPIC" => "t_x"}
    assert is_integer(req["pid"])
  end

  test "no release at the given path is an error", c do
    env = [{"POLIANKA_RELEASE", Path.join(c.base, "missing")}, {"RELEASE_COOKIE", "x"}]
    assert {out, 1} = System.cmd(c.bin, ["status"], env: env, stderr_to_stdout: true)
    assert out =~ "no release"
  end
end
