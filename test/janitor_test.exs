defmodule Polianka.JanitorTest do
  use ExUnit.Case, async: true
  alias Polianka.Janitor
  @moduletag :tmp_dir

  defp touch(p, days_ago, now) do
    File.mkdir_p!(Path.dirname(p))
    File.write!(p, "x")
    t = now - days_ago * 86_400
    File.touch!(p, t)
  end

  test "sweeps old tmp, extra releases, orphan builds, old logs", %{tmp_dir: d} do
    now = System.os_time(:second)
    touch(Path.join(d, "tmp/a/2026-01-01/f"), 9, now)
    File.touch!(Path.join(d, "tmp/a/2026-01-01"), now - 9 * 86_400)
    touch(Path.join(d, "tmp/a/2026-02-01/f"), 1, now)

    for i <- 1..12,
        do:
          (
            File.mkdir_p!(Path.join(d, "releases/r#{i}"))
            File.touch!(Path.join(d, "releases/r#{i}"), now - i * 3600)
          )

    File.ln_s!("r1", Path.join(d, "releases/current"))
    File.mkdir_p!(Path.join(d, "build/live"))
    File.mkdir_p!(Path.join(d, "build/gone"))
    wt = Path.join(d, "wt")
    File.mkdir_p!(Path.join(wt, "live"))
    touch(Path.join(d, "log/old.log"), 8, now)
    touch(Path.join(d, "log/new.log"), 1, now)
    touch(Path.join(d, "parity/o"), 10, now)

    dry = Janitor.sweep(root: d, worktrees: wt, apply: false, now: now)
    assert File.exists?(Path.join(d, "build/gone"))
    r = Janitor.sweep(root: d, worktrees: wt, now: now)
    assert r.deleted == dry.deleted
    refute File.exists?(Path.join(d, "tmp/a/2026-01-01"))
    assert File.exists?(Path.join(d, "tmp/a/2026-02-01"))
    refute File.exists?(Path.join(d, "releases/r11"))
    refute File.exists?(Path.join(d, "releases/r12"))
    assert File.exists?(Path.join(d, "releases/r10"))
    assert {:ok, _} = File.read_link(Path.join(d, "releases/current"))
    refute File.exists?(Path.join(d, "build/gone"))
    assert File.exists?(Path.join(d, "build/live"))
    refute File.exists?(Path.join(d, "log/old.log"))
    assert File.exists?(Path.join(d, "log/new.log"))
    refute File.exists?(Path.join(d, "parity/o"))
  end

  test "the releases current and current.prev point at are never pruned, however old", %{tmp_dir: d} do
    now = System.os_time(:second)

    for i <- 1..6 do
      File.mkdir_p!(Path.join(d, "releases/r#{i}"))
      File.touch!(Path.join(d, "releases/r#{i}"), now - i * 3600)
    end

    # the running release and the rollback one are the two oldest
    File.ln_s!("r6", Path.join(d, "releases/current"))
    File.ln_s!(Path.join(d, "releases/r5"), Path.join(d, "releases/current.prev"))

    Janitor.sweep(root: d, keep_releases: 2, now: now)
    assert File.dir?(Path.join(d, "releases/r6"))
    assert File.dir?(Path.join(d, "releases/r5"))
    assert File.dir?(Path.join(d, "releases/r1"))
    assert File.dir?(Path.join(d, "releases/r2"))
    refute File.exists?(Path.join(d, "releases/r3"))
    refute File.exists?(Path.join(d, "releases/r4"))
  end

  test "no worktrees dir known leaves builds alone; tmp_path layout", %{tmp_dir: d} do
    File.mkdir_p!(Path.join(d, "build/x"))
    Janitor.sweep(root: d)
    assert File.exists?(Path.join(d, "build/x"))
    assert Janitor.tmp_path(d, "imp", ~D[2026-03-01]) == Path.join(d, "tmp/imp/2026-03-01")
  end
end
