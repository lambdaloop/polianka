defmodule Polianka.Sandbox.SelfTestTest do
  use ExUnit.Case, async: true
  alias Polianka.Sandbox.SelfTest

  setup do
    dir = Path.join(System.tmp_dir!(), "selftest-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ok"))
    File.mkdir_p!(Path.join(dir, "ro"))
    File.chmod!(Path.join(dir, "ro"), 0o555)
    on_exit(fn -> File.chmod(Path.join(dir, "ro"), 0o755); File.rm_rf(dir) end)
    {:ok, dir: dir}
  end

  defp spec(rw, cwd), do: %{rw: rw, effective: %{tmp: nil}, inputs: %{cwd: cwd}}

  test "checks cover each writable dir plus /dev/shm and /proc/self", %{dir: dir} do
    names = spec([dir <> "/ok", dir <> "/missing"], dir) |> SelfTest.checks() |> Enum.map(& &1.name)
    assert "write #{dir}/ok" in names
    refute Enum.any?(names, &String.contains?(&1, "missing"))
    assert "/dev/shm" in names and "/proc/self" in names
  end

  test "the probe script reports ok and fail per check", %{dir: dir} do
    if File.stat!(dir <> "/ro").access == :read_write and System.get_env("USER") == "root", do: flunk("root ignores modes")
    checks = SelfTest.checks(spec([dir <> "/ok", dir <> "/ro"], dir)) |> Enum.reject(&(&1.kind == :proc or &1.name == "/dev/shm"))
    {out, 0} = System.cmd("sh", ["-c", SelfTest.script(checks)])
    res = SelfTest.parse(out)
    assert Enum.find(res, &(&1.name == "write #{dir}/ok")).ok
    bad = Enum.find(res, &(&1.name == "write #{dir}/ro"))
    refute bad.ok
    assert bad.error =~ ~r/denied|read-only|Permission/i
  end

  test "failures become one manager line that says hub bug, successes none" do
    assert SelfTest.message([%{name: "a", ok: true, error: nil}], "s1") == nil
    msg = SelfTest.message([%{name: "/dev/shm", ok: false, error: "Permission denied"}], "s1", "code_rw")
    assert msg =~ "s1" and msg =~ "/dev/shm (Permission denied)" and msg =~ "hub bug" and msg =~ "do not tell the session"
  end

  test "parse tolerates odd output" do
    assert [%{ok: false, error: "unexpected probe output"}] = SelfTest.parse("garbage\n")
  end

  # the end-to-end check: the same probe through the real bwrap + Landlock argv of a session
  @tag :bwrap
  test "a real session sandbox passes its own launch probe", %{dir: dir} do
    exec = Path.expand("../../priv/bin/polianka-exec", __DIR__)
    repo = Path.join(dir, "repo")
    home = Path.join(dir, "home")
    for d <- [repo, home, Path.join(home, ".config/polianka")], do: File.mkdir_p!(d)

    inp = %{session: "s_probe", access: %{write: [repo <> "/**"], data_write: [], commit: false}, repo: repo, cwd: repo,
            private_tmp: Path.join(dir, "ptmp"), home: home, config_dir: Path.join(home, ".config/polianka"),
            host_rw: [], landlock: File.exists?(exec) && exec || nil}

    assert {:ok, results} = SelfTest.run(inp)
    assert Enum.all?(results, & &1.ok), inspect(Enum.reject(results, & &1.ok))
    assert Enum.any?(results, &(&1.name == "/dev/shm")) and Enum.any?(results, &(&1.name == "/proc/self"))
  end
end
