defmodule Polianka.E2E.SandboxSecretsTest do
  @moduledoc """
  Audit R1: a command inside the real session sandbox (bwrap + Landlock via
  priv/bin/polianka-exec) tries to read the hub secrets ($POLIANKA_DATA cookie,
  secret_key_base, edge_token, core.db, another session's run dir,
  ~/.jcode/auth.json, ~/.claude/.credentials.json), read RELEASE_COOKIE from its
  env, and connect to epmd (127.0.0.1:4369) and the pinned distribution range.
  Every step must fail; its own run dir stays readable (control).

  Run: e2e/run_isolated.sh e2e/sandbox/secrets_test.exs
  (`make -C native/polianka_exec` first)
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 60_000

  @root Path.expand("../..", __DIR__)

  test "sandboxed command cannot read hub secrets or reach epmd/dist" do
    exec = Enum.find([Path.join(@root, "priv/bin/polianka-exec"), System.get_env("PE_EXEC")], &(&1 && File.regular?(&1)))
    unless exec, do: flunk("build priv/bin/polianka-exec: make -C native/polianka_exec")
    base = Path.join(System.tmp_dir!(), "pe-sec-e2e-#{System.unique_integer([:positive])}-#{System.pid()}")
    File.mkdir_p!(base)
    base = Polianka.Guard.Paths.os_realpath(base)
    on_exit(fn -> File.rm_rf(base) end)
    uh = Path.join(base, "user")
    data = Path.join(base, "data")
    jhome = Path.join(data, "edge/home")
    run = Path.join(data, "edge/run/s1")
    other = Path.join(data, "edge/run/s2")
    repo = Path.join(base, "repo")
    for d <- [jhome, run, other, repo, Path.join(uh, ".jcode"), Path.join(uh, ".claude")], do: File.mkdir_p!(d)
    secrets = for f <- ~w(cookie secret_key_base edge_token core.db), do: Path.join(data, f)
    secrets = secrets ++ [Path.join(other, "state.json"), Path.join(uh, ".jcode/auth.json"), Path.join(uh, ".claude/.credentials.json")]
    for f <- secrets, do: File.write!(f, "SECRET\n")
    File.write!(Path.join(run, "mine.txt"), "MINE\n")

    # a listener in the pinned dist range: reachable from outside, not from inside
    {lsock, dport} =
      Enum.find_value(4370..4379, fn p ->
        case :gen_tcp.listen(p, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true]) do
          {:ok, s} -> {s, p}
          _ -> nil
        end
      end) || flunk("no free port in 4370..4379")
    on_exit(fn -> :gen_tcp.close(lsock) end)
    {:ok, osock} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, oport} = :inet.port(osock)
    on_exit(fn -> :gen_tcp.close(osock) end)
    epmd_up = match?({:ok, _}, :gen_tcp.connect({127, 0, 0, 1}, 4369, [], 1000))

    steps =
      Enum.with_index(secrets, fn f, i -> "cat '#{f}' >/dev/null 2>&1; echo READ#{i}=$?" end) ++
        [~s(test -n "$RELEASE_COOKIE"; echo ENVCOOKIE=$?),
         "(exec 3<>/dev/tcp/127.0.0.1/4369) 2>/dev/null; echo EPMD=$?",
         "(exec 3<>/dev/tcp/127.0.0.1/#{dport}) 2>/dev/null; echo DIST=$?",
         "(exec 3<>/dev/tcp/127.0.0.1/#{oport}) 2>/dev/null; echo OPEN=$?",
         "cat '#{Path.join(run, "mine.txt")}'"]

    spec =
      Polianka.Sandbox.build(%{
        session: "s1", access: %{write: [], data_write: []}, repo: repo, cwd: repo,
        private_tmp: Path.join(run, "tmp"), home: uh, user_home: uh, config_dir: Path.join(uh, ".config/polianka"),
        host_rw: [jhome, run], data_dir: data, landlock: exec, new_session: true,
        argv: ["bash", "-c", Enum.join(steps, "\n")]
      })
    for d <- spec.mkdir, do: File.mkdir_p!(d)
    [bw | args] = spec.argv
    {out, code} = System.cmd(System.find_executable(bw) || bw, args, stderr_to_stdout: true, env: [{"RELEASE_COOKIE", "leaked"}])
    assert code == 0, out
    kv = for l <- String.split(out, "\n"), [_, k, v] <- [Regex.run(~r/^([A-Z0-9]+)=(\d+)$/, l)], into: %{}, do: {k, v}

    for i <- 0..(length(secrets) - 1), do: refute(kv["READ#{i}"] == "0", "read #{Enum.at(secrets, i)}: #{out}")
    refute kv["ENVCOOKIE"] == "0", "RELEASE_COOKIE visible"
    assert kv["EPMD"] not in [nil, "0"], "epmd reachable (outside up: #{epmd_up}): #{out}"
    assert kv["DIST"] not in [nil, "0"], "dist port #{dport} reachable: #{out}"
    assert kv["OPEN"] == "0", "control: other loopback ports stay reachable: #{out}"
    assert out =~ "MINE", "own run dir must stay readable: #{out}"
    # control: the same port is reachable outside the sandbox
    assert {:ok, c} = :gen_tcp.connect({127, 0, 0, 1}, dport, [], 1000)
    :gen_tcp.close(c)
  end
end
