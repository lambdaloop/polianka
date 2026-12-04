defmodule Polianka.Rel.HotReloadCheckTest do
  use ExUnit.Case, async: true

  # 8bd8ea8: `hot-reload.sh --check` never restarts or switches `current`, and sys.config is
  # compared as sorted terms. The script runs against a fake checkout (stub build-env.sh, deploy.sh
  # and release `bin/polianka`), so no build, node or git is touched.

  @script Path.expand("../../scripts/hot-reload.sh", __DIR__)

  defp release(dir, config, beam) do
    File.mkdir_p!(Path.join(dir, "lib/polianka-0.1/ebin"))
    File.mkdir_p!(Path.join(dir, "lib/polianka-0.1/priv"))
    File.mkdir_p!(Path.join(dir, "lib/dep-1"))
    File.mkdir_p!(Path.join(dir, "erts-14"))
    File.mkdir_p!(Path.join(dir, "releases/1"))
    File.write!(Path.join(dir, "releases/1/sys.config"), config)
    for f <- ~w(runtime.exs vm.args env.sh), do: File.write!(Path.join(dir, "releases/1/#{f}"), "same")
    File.write!(Path.join(dir, "lib/polianka-0.1/ebin/Elixir.A.beam"), beam)
  end

  defp fake_checkout(tmp, new_config, new_beam, hot_out \\ "{:ok, [loaded]}") do
    root = Path.join(tmp, "checkout")
    File.mkdir_p!(Path.join(root, "scripts"))
    File.mkdir_p!(Path.join(root, "var/data"))
    File.mkdir_p!(Path.join(root, "var/releases"))
    File.write!(Path.join(root, "var/data/cookie"), "c")
    File.cp!(@script, Path.join(root, "scripts/hot-reload.sh"))

    for s <- ~w(release-diff.sh node-hot-load.sh),
        do: File.cp!(Path.join(Path.dirname(@script), s), Path.join(root, "scripts/" <> s))

    File.write!(Path.join(root, "scripts/hot_load.exs"), "")

    old = Path.join(root, "var/releases/old")
    new = Path.join(root, "var/releases/new")
    release(old, "[{a,[1,2]},{b,[x,y]}].\n", "beam1")
    release(new, new_config, new_beam)
    File.ln_s!(old, Path.join(root, "var/releases/current"))

    File.write!(Path.join(root, "scripts/build-env.sh"), """
    PE_LOCK="$ROOT/var/.build.lock"
    pe_dirty_report() { :; }
    pe_lock() { return 0; }
    pe_resolve_commit() { echo deadbeef; }
    pe_detach_at() { return 0; }
    pe_src_fp() { echo nofp; }
    pe_reattach_main() { return 0; }
    """)

    deploy = Path.join(root, "scripts/deploy.sh")

    File.write!(
      deploy,
      "#!/bin/sh\nln -sfn #{new} #{root}/var/releases/current.tmp && mv -T #{root}/var/releases/current.tmp #{root}/var/releases/current\n"
    )

    File.chmod!(deploy, 0o755)

    for r <- [old, new] do
      File.mkdir_p!(Path.join(r, "bin"))
      bin = Path.join(r, "bin/polianka")

      File.write!(bin, """
      #!/bin/sh
      case "$*" in
        *lib_dir*) echo #{old}/lib/polianka-0.1 ;;
        *hot_load.exs*) printf '%b\\n' "#{hot_out}" ;;
        *) echo "%{}" ;;
      esac
      """)

      File.chmod!(bin, 0o755)
    end

    root
  end

  defp run_check(root, tmp) do
    File.chmod!(Path.join(root, "scripts/hot-reload.sh"), 0o755)

    System.cmd("bash", [Path.join(root, "scripts/hot-reload.sh"), "--check"],
      env: [
        {"HOME", tmp},
        {"HOT_RELOAD_LOG", Path.join(tmp, "hr.log")},
        {"PE_LOCK_HELD", "1"},
        {"RELEASE_COOKIE", nil},
        {"POLIANKA_TOPICS_DIR", Path.join(tmp, "topics")}
      ],
      stderr_to_stdout: true
    )
  end

  @tag :tmp_dir
  test "reordered sys.config terms are no restart reason and current stays on the old release", %{tmp_dir: tmp} do
    root = fake_checkout(tmp, "[{b,[y,x]},{a,[2,1]}].\n", "beam2")
    {out, code} = run_check(root, tmp)

    assert code == 0, out
    assert out =~ "changed modules (1): Elixir.A"
    assert out =~ "check only: these would load live"
    refute out =~ "restart needed"
    assert File.read_link!(Path.join(root, "var/releases/current")) == Path.join(root, "var/releases/old")
  end

  @tag :tmp_dir
  test "a real sys.config change reports restart needed but exits 3 without restarting or switching", %{tmp_dir: tmp} do
    root = fake_checkout(tmp, "[{a,[1,3]},{b,[x,y]}].\n", "beam2")
    {out, code} = run_check(root, tmp)

    assert code == 3, out
    assert out =~ "restart needed: releases/sys.config changed"
    assert File.read_link!(Path.join(root, "var/releases/current")) == Path.join(root, "var/releases/old")
    refute File.exists?(Path.join(root, "var/restart-result.json"))
  end

  @tag :tmp_dir
  test "check restores current and current.prev to where they pointed before", %{tmp_dir: tmp} do
    root = fake_checkout(tmp, "[{a,[1,2]},{b,[x,y]}].\n", "beam2")
    rels = Path.join(root, "var/releases")
    other = Path.join(rels, "other")
    File.cp_r!(Path.join(rels, "old"), other)
    File.rm!(Path.join(rels, "current"))
    File.ln_s!(other, Path.join(rels, "current"))
    File.ln_s!(Path.join(rels, "new"), Path.join(rels, "current.prev"))

    File.write!(Path.join(root, "scripts/deploy.sh"), """
    #!/bin/sh
    ln -sfn #{rels}/new #{rels}/current.tmp && mv -T #{rels}/current.tmp #{rels}/current
    ln -sfn #{other} #{rels}/current.prev
    """)

    {out, code} = run_check(root, tmp)

    assert code == 0, out
    assert File.read_link!(Path.join(rels, "current")) == other
    assert File.read_link!(Path.join(rels, "current.prev")) == Path.join(rels, "new")
  end

  @tag :tmp_dir
  test "a node warning printed after the answer, a removed export, is logged, not fatal", %{tmp_dir: tmp} do
    warn = "03:22:52.498 [warning] hot load: Polianka.Sandbox.Session no longer exports [polianka_exec/0]"
    root = fake_checkout(tmp, "[{a,[1,2]},{b,[x,y]}].\n", "beam2", "{:ok, [loaded]}\\n#{warn}")
    {out, code} = run_check(root, tmp)

    assert code == 0, out
    assert out =~ "node warning: #{warn}"
    assert out =~ "node: {:ok, [loaded]}"
    assert out =~ "check only: these would load live"
    refute out =~ "unexpected answer"
  end

  defp run_load(root, tmp, args) do
    File.chmod!(Path.join(root, "scripts/hot-reload.sh"), 0o755)

    System.cmd("bash", [Path.join(root, "scripts/hot-reload.sh"), "--no-restart", "--watch-seconds", "0" | args],
      env: [
        {"HOME", tmp},
        {"HOT_RELOAD_LOG", Path.join(tmp, "hr.log")},
        {"PE_LOCK_HELD", "1"},
        {"RELEASE_COOKIE", nil},
        {"POLIANKA_TOPICS_DIR", Path.join(tmp, "topics")}
      ],
      stderr_to_stdout: true
    )
  end

  @tag :tmp_dir
  test "B161: a later run covers a request for the main tip but not one for an explicit commit", %{tmp_dir: tmp} do
    root = fake_checkout(tmp, "[{a,[1,2]},{b,[x,y]}].\n", "beam2")
    # a run that started far in the future of any request has succeeded
    File.write!(Path.join(root, "var/.hot-reload-last-ok"), "#{System.os_time(:nanosecond) + 600_000_000_000}\n")

    {out, 0} = run_load(root, tmp, [])
    assert out =~ "covered by a run that started after this request"

    {out, _} = run_load(root, tmp, ["cafebabe"])
    refute out =~ "covered by a run"
  end
end
