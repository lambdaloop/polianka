defmodule Polianka.Tools.WorktreeFixesTest do
  use ExUnit.Case, async: false

  # git create and commit on NFS under 8-BEAM load took over the 60 s ExUnit default
  @moduletag timeout: 180_000

  alias Polianka.Tools
  alias Polianka.Tools.{Ctx, Worktree}
  alias Polianka.Jcode.Daemon

  setup do
    base = Path.join(System.tmp_dir!(), "wtf_#{System.unique_integer([:positive])}") |> Path.expand()
    repo = Path.join(base, "repo")
    init!(repo)
    prev = Application.get_env(:polianka, :data_dir)
    Polianka.Config.put_test(:data_dir, Path.join(base, "data"))
    start_supervised!(Polianka.Worktrees)

    on_exit(fn ->
      if prev, do: Polianka.Config.put_test(:data_dir, prev), else: Polianka.Config.delete_test(:data_dir)
      File.rm_rf(base)
    end)

    ctx = Ctx.build("s1", "t_fix", repo, "build", wt_root: base, budget_ms: 120_000, emit: fn _, _, _, _ -> :ok end)
    {:ok, ctx: ctx, repo: repo, base: base}
  end

  defp init!(r) do
    File.mkdir_p!(r)

    for a <- [~w(init -q -b main), ~w(config user.email t@t), ~w(config user.name t)],
        do: {_, 0} = System.cmd("git", a, cd: r)

    File.write!(Path.join(r, "a.txt"), "a\n")
    File.mkdir_p!(Path.join(r, ".tracked"))
    File.write!(Path.join(r, ".tracked/keep"), "k\n")
    {_, 0} = System.cmd("git", ~w(add -A), cd: r)
    {_, 0} = System.cmd("git", ~w(commit -q -m init), cd: r)
  end

  defp tracked(wt), do: elem(System.cmd("git", ~w(ls-files), cd: wt), 0) |> String.split("\n", trim: true)

  test "commit leaves untracked tool dirs and dot-dirs out, keeps tracked dot-dirs", %{ctx: ctx} do
    {:ok, _} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "c1"})
    wt = Path.join([ctx.cwd, "dev", "worktrees", "c1"])

    for {f, c} <- [
          {"b.txt", "b"},
          {".mixhome/x", "x"},
          {"_build/y", "y"},
          {"var/build/z", "z"},
          {".tracked/new", "n"},
          {"src/node_modules/q", "q"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(wt, f)))
      File.write!(Path.join(wt, f), c)
    end

    assert {:ok, %{"text" => t}} =
             Tools.call(ctx, "hub_worktree", %{"op" => "commit", "name" => "c1", "message" => "m"})

    assert t =~ "Committed"
    assert t =~ "Left out untracked tool dirs"
    files = tracked(wt)
    assert "b.txt" in files and ".tracked/new" in files
    refute Enum.any?(files, &String.starts_with?(&1, [".mixhome", "_build", "var/build", "src/node_modules"]))
  end

  test "git_write_dirs is narrow and the sandbox grants it with the worktree dir", %{repo: repo, base: base} do
    dirs = Worktree.git_write_dirs(repo, "t_fix")
    g = Path.join(repo, ".git")
    assert Path.join(g, "worktrees") in dirs and Path.join(g, "objects") in dirs
    assert Enum.any?(dirs, &String.ends_with?(&1, "refs/heads/polianka/wt/t_fix"))
    refute g in dirs
    refute Path.join(g, "refs") in dirs
    wtd = Path.join([repo, "dev", "worktrees"])
    File.mkdir_p!(wtd)

    inp =
      Polianka.Sandbox.Session.input(
        id: "s9",
        access: %{},
        cwd: repo,
        run: Path.join(base, "run"),
        landlock: nil,
        worktree_dirs: [wtd],
        worktree_topic: "t_fix"
      )

    for d <- [wtd | dirs], do: assert(d in inp.access["write"])
  end

  test "a mix worktree gets _build seeded in the background", %{ctx: ctx, repo: repo, base: base} do
    # keep the node-local build dir inside this test's tmp base: a leftover there would skip seeding
    System.put_env("PE_BUILD_LOCAL", Path.join(base, "nvme/elixir"))
    on_exit(fn -> System.delete_env("PE_BUILD_LOCAL") end)
    File.write!(Path.join(repo, "mix.exs"), "")
    for lib <- ~w(jason polianka), do: File.mkdir_p!(Path.join([repo, "_build/test/lib", lib, "ebin"]))
    File.write!(Path.join(repo, "_build/test/lib/jason/ebin/x.beam"), "b")
    File.mkdir_p!(Path.join(repo, "_build/prod/lib/big"))
    assert Worktree.build_source(repo) == Path.join(repo, "_build")
    {:ok, %{"text" => t}} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "m1"})
    assert t =~ ".polianka-seeding"
    b = Path.join([repo, "dev", "worktrees", "m1", "_build"])
    Enum.find_value(1..100, fn _ -> File.exists?(Path.join(b, ".polianka-seeded")) or (Process.sleep(50) && nil) end)
    refute File.exists?(Path.join(b, ".polianka-seeding"))
    assert File.read!(Path.join(b, "test/lib/jason/ebin/x.beam")) == "b"
    refute File.exists?(Path.join(b, "prod"))
    # a private copy, not a link back to the checkout
    refute match?({:ok, _}, File.read_link(Path.join(b, "test/lib/jason")))
  end

  test "a seeded _build keeps a link into the repo working from the worktree", %{ctx: ctx, repo: repo, base: base} do
    System.put_env("PE_BUILD_LOCAL", Path.join(base, "nvme/elixir"))
    on_exit(fn -> System.delete_env("PE_BUILD_LOCAL") end)
    File.write!(Path.join(repo, ".gitignore"), "_build\n")
    File.write!(Path.join(repo, "mix.exs"), "")
    File.mkdir_p!(Path.join(repo, "priv/static"))
    File.write!(Path.join(repo, "priv/static/x.txt"), "x")
    {_, 0} = System.cmd("git", ~w(add -A), cd: repo, env: Polianka.SafeEnv.env())
    {_, 0} = System.cmd("git", ~w(commit -q -m priv), cd: repo, env: Polianka.SafeEnv.env())
    # the checkout's build links its priv back to the repo, as mix does
    File.mkdir_p!(Path.join(repo, "_build/test/lib/polianka/ebin"))
    File.write!(Path.join(repo, "_build/test/lib/polianka/ebin/x.beam"), "b")
    File.ln_s!("../../../../priv", Path.join(repo, "_build/test/lib/polianka/priv"))

    {:ok, %{"text" => t}} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "p1"})
    assert t =~ ".polianka-seeding"
    wt = Path.join([repo, "dev", "worktrees", "p1"])
    b = Path.join(wt, "_build")
    Polianka.TestWait.until(fn -> File.exists?(Path.join(b, ".polianka-seeded")) end)

    # the build's relative priv link resolves through the node-local tree dir, which links the worktree's priv
    {:ok, node_build} = File.read_link(b)
    assert File.read_link(Path.join(Path.dirname(node_build), "priv")) == {:ok, Path.join(wt, "priv")}
    assert File.read!(Path.join(b, "test/lib/polianka/priv/static/x.txt")) == "x"
  end

  test "seeding from a lane build writes absolute priv links that resolve in the worktree", %{repo: repo, base: base} do
    File.write!(Path.join(repo, "mix.exs"), "")
    File.mkdir_p!(Path.join(repo, "deps/phoenix/priv/static"))
    File.write!(Path.join(repo, "deps/phoenix/priv/static/phoenix.js"), "js")
    # a lane build sits 6 levels below the checkout, so mix links its priv dirs 6 levels up
    lane = Path.join(repo, "var/build/l1")
    for lib <- ~w(phoenix polianka), do: File.mkdir_p!(Path.join([lane, "test/lib", lib, "ebin"]))
    File.ln_s!("../../../../../../deps/phoenix/priv", Path.join(lane, "test/lib/phoenix/priv"))
    # the app's own priv links into the lane's checkout, var/wt/<lane>/priv (5 up)
    File.ln_s!("../../../../../wt/l1/priv", Path.join(lane, "test/lib/polianka/priv"))

    wt = Path.join(base, "wt")
    File.mkdir_p!(Path.join(wt, "priv"))
    File.write!(Path.join(wt, "priv/own.txt"), "wt")
    File.ln_s!(Path.join(repo, "deps"), Path.join(wt, "deps"))
    Worktree.do_seed(lane, Path.join(wt, "_build"))

    for lib <- ~w(phoenix polianka) do
      {:ok, target} = File.read_link(Path.join([wt, "_build/test/lib", lib, "priv"]))
      assert Path.type(target) == :absolute, "#{lib} priv link is relative: #{target}"
    end

    assert File.read_link(Path.join(wt, "_build/test/lib/phoenix/priv")) == {:ok, Path.join(wt, "deps/phoenix/priv")}
    assert File.read!(Path.join(wt, "_build/test/lib/phoenix/priv/static/phoenix.js")) == "js"
    # the app's own priv is the worktree's, not the checkout's
    assert File.read!(Path.join(wt, "_build/test/lib/polianka/priv/own.txt")) == "wt"
  end

  test "a worktree create replies with the tree on disk, not \"still running\", when the reply budget is short", %{
    ctx: ctx
  } do
    ctx = Map.put(ctx, :budget_ms, 1)

    {:ok, %{"text" => t}} = Tools.call(ctx, "hub_worktree", %{"op" => "create", "name" => "b1"})

    refute t =~ "still running"
    assert [_, path] = Regex.run(~r/created at (\S+) \(repo /, t)
    assert File.dir?(path)
  end

  test "no _build source: no seeding", %{repo: repo, base: base} do
    File.write!(Path.join(repo, "mix.exs"), "")
    assert Worktree.build_source(repo) == nil
    refute Worktree.seed_build(repo, Path.join(base, "wt"))
  end

  test "per-session tool homes live in run/tmp and are seeded from the node's", %{base: base} do
    run = Path.join(base, "run")
    env = Map.new(Daemon.tool_home_env(run))
    assert env["MIX_HOME"] == Path.join(run, "tmp/mix")
    assert env["HEX_HOME"] == Path.join(run, "tmp/hex")
    mix = Path.join(base, "nodemix")
    hex = Path.join(base, "nodehex")
    File.mkdir_p!(Path.join(mix, "archives"))
    File.write!(Path.join(mix, "archives/hex.ez"), "h")
    File.mkdir_p!(Path.join(hex, "packages/hexpm"))
    File.write!(Path.join(hex, "packages/hexpm/jason-1.0.tar"), "t")
    File.write!(Path.join(hex, "cache.ets"), "c")
    Daemon.seed_tool_homes(run, %{"MIX_HOME" => mix, "HEX_HOME" => hex})
    assert File.read!(Path.join(env["MIX_HOME"], "archives/hex.ez")) == "h"
    assert File.read!(Path.join(env["HEX_HOME"], "cache.ets")) == "c"
    tar = Path.join(env["HEX_HOME"], "packages/hexpm/jason-1.0.tar")
    assert {:ok, _} = File.read_link(tar)
    assert File.read!(tar) == "t"
  end

  test "async seeding returns at once and a task fills the homes", %{base: base} do
    run = Path.join(base, "arun")
    env = Map.new(Daemon.tool_home_env(run))
    mix = Path.join(base, "amix")
    hex = Path.join(base, "ahex")
    File.mkdir_p!(Path.join(mix, "archives"))
    File.write!(Path.join(mix, "archives/hex.ez"), "h")
    File.mkdir_p!(Path.join(hex, "packages/hexpm"))
    for i <- 1..200, do: File.write!(Path.join(hex, "packages/hexpm/p#{i}.tar"), "t")
    ms = Daemon.seed_tool_homes(run, %{"MIX_HOME" => mix, "HEX_HOME" => hex}, :async)
    assert ms < 500
    ready = fn -> File.exists?(Path.join(env["HEX_HOME"], ".seeded")) end

    Enum.find(1..100, fn _ ->
      ready.() ||
        (
          Process.sleep(100)
          false
        )
    end)

    assert ready.()
    assert File.read!(Path.join(env["MIX_HOME"], "archives/hex.ez")) == "h"
    assert File.read!(Path.join(env["HEX_HOME"], "packages/hexpm/p200.tar")) == "t"
    refute File.exists?(env["MIX_HOME"] <> ".seeding")
  end
end
