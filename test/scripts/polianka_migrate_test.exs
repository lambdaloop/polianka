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

  test "the request names the pinned release and the checkout's pjcode, and the pin is held while it runs", c do
    rel = Path.join(c.base, "relroot")
    File.mkdir_p!(Path.join(rel, "bin"))

    File.write!(Path.join(rel, "bin/polianka"), """
    #!/usr/bin/env bash
    printf '%s\\n' "$*" >"$FAKE_LOG"
    flock -n -x "$(dirname "$0")/../.in-use" true && echo "pin: free" || echo "pin: held"
    echo "@@exit 0"
    """)

    File.chmod!(Path.join(rel, "bin/polianka"), 0o755)
    File.write!(Path.join(c.base, "bin/pjcode"), "#!/usr/bin/env bash\necho pjcode 2\n")
    File.chmod!(Path.join(c.base, "bin/pjcode"), 0o755)
    env = [{"POLIANKA_RELEASE", Path.join(rel, "bin/polianka")}, {"RELEASE_COOKIE", "x"}, {"FAKE_LOG", c.log}]
    assert {"pin: held\n", 0} = System.cmd(c.bin, ["window", "--dry-run"], env: env, stderr_to_stdout: true)
    req = request(c)
    assert req["release_dir"] == rel
    assert req["pjcode"] == Path.join(c.base, "bin/pjcode")
    # released again once the script has exited
    assert {_, 0} = System.cmd("flock", ["-n", "-x", Path.join(rel, ".in-use"), "true"], env: [])
  end

  test "no release at the given path is an error", c do
    env = [{"POLIANKA_RELEASE", Path.join(c.base, "missing")}, {"RELEASE_COOKIE", "x"}]
    assert {out, 1} = System.cmd(c.bin, ["status"], env: env, stderr_to_stdout: true)
    assert out =~ "no release"
  end
end
