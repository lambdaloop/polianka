defmodule Polianka.Sandbox.SelfTestTest do
  use ExUnit.Case, async: true
  alias Polianka.Sandbox.SelfTest

  setup do
    dir = Path.join(System.tmp_dir!(), "selftest-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ok"))
    File.mkdir_p!(Path.join(dir, "ro"))
    File.chmod!(Path.join(dir, "ro"), 0o555)

    on_exit(fn ->
      File.chmod(Path.join(dir, "ro"), 0o755)
      File.rm_rf(dir)
    end)

    {:ok, dir: dir}
  end

  defp spec(rw, cwd), do: %{rw: rw, effective: %{tmp: nil}, inputs: %{cwd: cwd}}

  test "checks cover each writable dir plus /dev/shm and /proc/self", %{dir: dir} do
    names = spec([dir <> "/ok", dir <> "/missing"], dir) |> SelfTest.checks() |> Enum.map(& &1.name)
    assert "write #{dir}/ok" in names
    refute Enum.any?(names, &String.contains?(&1, "missing"))
    assert "/dev/shm" in names and "/proc/self" in names
  end

  describe "git metadata probe" do
    setup %{dir: dir} do
      dir = Polianka.Guard.Paths.os_realpath(dir)
      repo = Path.join(dir, "repo")
      File.mkdir_p!(Path.join(repo, ".git"))
      {:ok, repo: repo}
    end

    defp git_names(spec), do: spec |> SelfTest.checks() |> Enum.filter(&(&1.kind == :git)) |> Enum.map(& &1.name)

    test "a read-only session (git dir not writable) is not probed", %{repo: repo} do
      # no write grant at all, and a write grant on the repo whose .git is a read-only overlay
      assert git_names(spec([], repo)) == []
      assert git_names(Map.put(spec([repo], repo), :ro_overlays, [repo <> "/.git"])) == []
      assert git_names(spec([repo <> "/lib"], repo)) == []
    end

    test "a session that may write its git dir is probed", %{repo: repo} do
      assert git_names(spec([repo, repo <> "/.git"], repo)) == ["git metadata"]
      assert git_names(spec([repo <> "/.git"], repo)) == ["git metadata"]
      # a grant re-bound on top of its own read-only overlay still counts
      assert git_names(Map.put(spec([repo, repo <> "/.git"], repo), :ro_overlays, [repo <> "/.git/hooks"])) == [
               "git metadata"
             ]
    end

    test "a broken git dir still fails loudly when it is probed", %{repo: repo} do
      if System.get_env("USER") == "root", do: flunk("root ignores modes")

      assert [%{name: "git metadata"}] =
               SelfTest.checks(spec([repo <> "/.git"], repo)) |> Enum.filter(&(&1.kind == :git))

      System.cmd("git", ["init", "-q", repo <> "/g2"])
      {out, 0} = System.cmd("sh", ["-c", SelfTest.script([%{name: "git metadata", kind: :git, path: repo <> "/g2"}])])
      assert [%{ok: true}] = SelfTest.parse(out)
      File.chmod!(Path.join(repo, "g2/.git"), 0o555)
      on_exit(fn -> File.chmod(Path.join(repo, "g2/.git"), 0o755) end)
      {out, 0} = System.cmd("sh", ["-c", SelfTest.script([%{name: "git metadata", kind: :git, path: repo <> "/g2"}])])
      assert [%{name: "git metadata", ok: false}] = SelfTest.parse(out)
    end
  end

  test "access-v2-fix: a data_write (no delete) path is probed without deleting", %{dir: dir} do
    if System.get_env("USER") == "root", do: flunk("root ignores modes")
    nd = dir <> "/nodel"
    File.mkdir_p!(nd)

    sp = %{
      rw: [dir <> "/ok", nd],
      effective: %{tmp: nil, writes: [%{path: nd, kind: :data_write}]},
      inputs: %{cwd: dir}
    }

    checks = SelfTest.checks(sp) |> Enum.filter(&String.starts_with?(&1.name, "write "))
    assert Enum.find(checks, &(&1.path == nd)).kind == :append
    assert Enum.find(checks, &(&1.path == dir <> "/ok")).kind == :write
    # first probe creates the stable file; then the dir loses its entry rights (no create, no delete)
    # and the probe still passes, so it needs no delete right
    {out, 0} = System.cmd("sh", ["-c", SelfTest.script(checks)])
    assert Enum.all?(SelfTest.parse(out), & &1.ok)
    File.chmod!(nd, 0o555)
    on_exit(fn -> File.chmod(nd, 0o755) end)
    {out, 0} = System.cmd("sh", ["-c", SelfTest.script(checks)])
    assert Enum.all?(SelfTest.parse(out), & &1.ok)
  end

  test "the probe script reports ok and fail per check", %{dir: dir} do
    if File.stat!(dir <> "/ro").access == :read_write and System.get_env("USER") == "root",
      do: flunk("root ignores modes")

    checks =
      SelfTest.checks(spec([dir <> "/ok", dir <> "/ro"], dir))
      |> Enum.reject(&(&1.kind == :proc or &1.name == "/dev/shm"))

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

    assert msg =~ "s1" and msg =~ "/dev/shm (Permission denied)" and msg =~ "hub bug" and
             msg =~ "do not tell the session"
  end

  describe "bind_gaps: the access record against the sandbox binds" do
    test "a granted folder that is bound writable is no gap", %{dir: dir} do
      inp = %{access: %{"write" => [dir <> "/ok/**"], "data_write" => []}}
      assert SelfTest.bind_gaps(inp, spec([dir <> "/ok"], dir)) == []
      # an ancestor bound writable covers it too
      assert SelfTest.bind_gaps(inp, spec([dir], dir)) == []
    end

    test "a granted folder that is not bound, or sits under a read-only overlay, is a gap", %{dir: dir} do
      inp = %{access: %{"write" => [dir <> "/ok"], "data_write" => []}}
      assert [%{name: n, ok: false}] = SelfTest.bind_gaps(inp, spec([], dir))
      assert n == "bind " <> dir <> "/ok"
      ro = Map.put(spec([dir], dir), :ro_overlays, [dir <> "/ok"])
      assert [%{ok: false}] = SelfTest.bind_gaps(inp, ro)
    end

    test "the mount on top decides: a grant bound again over a read-only overlay is no gap", %{dir: dir} do
      inp = %{access: %{"write" => [dir <> "/ok"], "data_write" => []}}

      binds = fn last ->
        [
          %{op: "ro-bind", dst: "/"},
          %{op: "bind", dst: dir},
          %{op: "ro-bind", dst: dir <> "/ok"},
          %{op: last, dst: dir <> "/ok"}
        ]
      end

      sp = fn last -> Map.put(spec([dir], dir), :binds, binds.(last)) end
      assert SelfTest.bind_gaps(inp, sp.("bind")) == []
      assert [%{ok: false}] = SelfTest.bind_gaps(inp, sp.("ro-bind"))
    end

    test "a grant through a symlink is bound by its real folder, an unbound one is a gap", %{dir: dir} do
      # the home is a symlink (as ~/ghome is): the record says link/..., the bind is the real folder
      File.mkdir_p!(Path.join(dir, "real/proj/ok"))
      File.mkdir_p!(Path.join(dir, "real/proj/other"))
      File.ln_s!(Path.join(dir, "real"), Path.join(dir, "link"))
      real_dir = Polianka.Sandbox.realpath_loose(dir, Polianka.Sandbox.real_fs())
      real_ok = Path.join(real_dir, "real/proj/ok")
      sp = Map.put(spec([], dir), :binds, [%{op: "ro-bind", dst: "/"}, %{op: "bind", dst: real_ok}])

      through = %{access: %{"write" => [Path.join(dir, "link/proj/ok") <> "/**"], "data_write" => []}}
      assert SelfTest.bind_gaps(through, sp) == []

      unbound = %{access: %{"write" => [Path.join(dir, "link/proj/other")], "data_write" => []}}
      assert [%{ok: false, name: name}] = SelfTest.bind_gaps(unbound, sp)
      assert name == "bind " <> Path.join(dir, "link/proj/other")
    end

    test "a missing folder or a relative entry is not checked", %{dir: dir} do
      inp = %{access: %{"write" => [dir <> "/missing", "rel/path"], "data_write" => []}}
      assert SelfTest.bind_gaps(inp, spec([], dir)) == []
    end

    test "a gap reaches the manager line as a hub bug", %{dir: dir} do
      inp = %{access: %{"write" => [dir <> "/ok"], "data_write" => []}}
      msg = SelfTest.message(SelfTest.bind_gaps(inp, spec([], dir)), "scout")
      assert msg =~ "hub bug" and msg =~ "bind " <> dir <> "/ok"
    end
  end

  test "parse tolerates odd output" do
    assert [%{ok: false, error: "unexpected probe output"}] = SelfTest.parse("garbage\n")
  end

  # the end-to-end check: the same probe through the real bwrap argv of a session
  @tag :bwrap
  test "a real session sandbox passes its own launch probe", %{dir: dir} do
    repo = Path.join(dir, "repo")
    home = Path.join(dir, "home")
    for d <- [repo, home, Path.join(home, ".config/polianka"), Path.join(dir, "ptmp")], do: File.mkdir_p!(d)

    inp = %{
      session: "s_probe",
      access: %{write: [repo <> "/**"], data_write: [], commit: false},
      repo: repo,
      cwd: repo,
      private_tmp: Path.join(dir, "ptmp"),
      home: home,
      config_dir: Path.join(home, ".config/polianka"),
      host_rw: []
    }

    assert {:ok, results} = SelfTest.run(inp)
    assert Enum.all?(results, & &1.ok), inspect(Enum.reject(results, & &1.ok))
    assert Enum.any?(results, &(&1.name == "/dev/shm")) and Enum.any?(results, &(&1.name == "/proc/self"))
  end
end
