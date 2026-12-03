defmodule Polianka.Access.JudgeTest do
  use ExUnit.Case, async: true
  alias Polianka.Access
  alias Polianka.Access.Judge

  @moduletag :tmp_dir

  # the judge resolves symlinks and tmp/ is a link to local disk (test_helper.exs): use the real path
  setup %{tmp_dir: d}, do: {:ok, tmp_dir: Polianka.TestPaths.real(d)}

  # a session whose enforced record writes the repo `pe` and its own worktree dir (cases 1, 2, 4, 11, 21)
  defp rec(dir, o \\ %{}) do
    Map.merge(
      Access.from_declared(
        %{
          "write" => [Path.join(dir, "pe"), Path.join(dir, "pi/dev/worktrees")],
          "commit" => true,
          "network" => "hub-only"
        },
        dir,
        dir
      ),
      o
    )
  end

  test "a new path under a granted repo is covered (cases 1, 2, 4, 11, 21)", %{tmp_dir: d} do
    r = rec(d)
    add = %{"write" => [Path.join(d, "pe/dev/worktrees/db-fixes"), Path.join(d, "pi/dev/worktrees/watch-v2")]}
    m = Judge.missing(r, add, d)
    assert Judge.covered?(m)
    assert [l1, l2] = Judge.explain(r, add, d)
    assert l1 =~ "writable (under #{Path.join(d, "pe")})" and l2 =~ "writable"
  end

  test "relative entries resolve against the session cwd (cases 13 and 16)", %{tmp_dir: d} do
    File.mkdir_p!(Path.join(d, "pe/wt"))
    r = Access.from_declared(%{"write" => ["**"]}, Path.join(d, "pe"), Path.join(d, "pe/wt"))
    # `**` is the root, `dev/specs/**` is under the worktree the session runs in
    cwd = Path.join(d, "pe/wt")
    assert Judge.covered?(Judge.missing(r, %{"write" => ["dev/specs/**"]}, cwd))
    assert Judge.canon_add(%{"write" => ["crates/**"]}, cwd)["write"] == [Path.join(cwd, "crates")]
    # a relative entry that really is outside stays missing
    m = Judge.missing(r, %{"write" => ["../../outside"]}, cwd)
    assert m["write"] == ["../../outside"]
  end

  test "a symlinked spelling is the same folder (case 18: /home vs /groups)", %{tmp_dir: d} do
    real = Path.join(d, "groups/u")
    File.mkdir_p!(real)
    File.mkdir_p!(Path.join(d, "home"))
    File.ln_s!(real, Path.join(d, "home/u"))
    r = %{rec(d) | "rw" => [real]}
    assert Judge.covered?(Judge.missing(r, %{"write" => [Path.join(d, "home/u/.jcode/config.toml")]}, d))
  end

  test "what the record lacks is still missing: outside paths, commit, network, jobs", %{tmp_dir: d} do
    r = %{rec(d) | "commit" => false}

    m =
      Judge.missing(
        r,
        %{"write" => ["/etc/x"], "commit" => true, "network" => "on", "jobs" => true, "job_hosts" => ["login2"]},
        d
      )

    assert m == %{
             "write" => ["/etc/x"],
             "data_write" => [],
             "credentials" => [],
             "job_hosts" => ["login2"],
             "commit" => true,
             "jobs" => true,
             "network" => "on"
           }

    refute Judge.covered?(m)
    # network hub-only is not enough for on, but is enough for hub-only
    assert Judge.missing(rec(d), %{"network" => "hub-only"}, d)["network"] == nil
    assert Judge.missing(rec(d), %{"network" => "on"}, d)["network"] == "on"
  end

  test "data_write is covered by writes but write is not covered by a no-delete data dir", %{tmp_dir: d} do
    r = %{rec(d) | "nodelete" => [Path.join(d, "data")]}
    assert Judge.covered?(Judge.missing(r, %{"data_write" => [Path.join(d, "pe/x")]}, d))
    assert Judge.covered?(Judge.missing(r, %{"data_write" => [Path.join(d, "data/run1")]}, d))
    refute Judge.covered?(Judge.missing(r, %{"write" => [Path.join(d, "data/run1")]}, d))
  end

  test "the declared access also counts (a listed entry is covered before the sandbox restarts)", %{tmp_dir: d} do
    r = Access.none()
    cur = %{"write" => ["/x/y"], "commit" => true, "job_hosts" => ["login2"], "network" => "on"}

    m =
      Judge.missing(
        r,
        %{"write" => ["/x/y"], "commit" => true, "job_hosts" => ["login2"], "network" => "hub-only"},
        d,
        cur
      )

    assert Judge.covered?(m)
  end

  test "view and line carry the record, the masks and the routes", %{tmp_dir: d} do
    r = rec(d, %{"masked" => ["/home/u/.ssh", "/home/u/.netrc"]})
    v = Access.view(r)
    assert Enum.any?(v["writable"], &(&1["path"] == Path.join(d, "pe") and &1["delete"]))
    assert v["masked"] == ["/home/u/.ssh", "/home/u/.netrc"]
    assert [%{"name" => "commands outside the sandbox"} | _] = v["routes"]
    line = Access.line(r)
    assert line =~ "secrets masked (2)" and line =~ "hub_run_approved" and line =~ "hub_access"
  end
end
