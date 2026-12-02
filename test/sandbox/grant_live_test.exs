defmodule Polianka.GrantLiveTest do
  @moduledoc "An allowed grant reaches the running sandbox (grantlive): spec rules, daemon respec, pending/applied UI."
  use ExUnit.Case, async: true
  alias Polianka.Jcode.Daemon
  alias Polianka.Sandbox
  alias Polianka.Sandbox.Session, as: SbSession

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-gl-#{System.unique_integer([:positive])}")
    for d <- ~w(run home uhome topic/.git repo/.git/hooks repo/lib repo/test), do: File.mkdir_p!(Path.join(dir, d))
    File.write!(Path.join(dir, "repo/.git/config"), "")
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, dir: dir, run: Path.join(dir, "run"), repo: Path.join(dir, "repo")}
  end

  defp inp(dir, access, extra \\ []) do
    SbSession.input(
      [
        id: "s1",
        access: access,
        repo: Path.join(dir, "topic"),
        cwd: Path.join(dir, "topic"),
        home: Path.join(dir, "home"),
        run: Path.join(dir, "run"),
        user_home: Path.join(dir, "uhome"),
        landlock: nil,
        git_repos: [Path.join(dir, "repo")]
      ] ++ extra
    )
  end

  defp real(p),
    do:
      Path.expand(p)
      |> then(
        &case :file.read_link_all(&1) do
          _ -> &1
        end
      )

  test "(c) commit: true makes the .git of the repo holding the write grants writable (hooks/config stay read-only)", %{
    dir: dir,
    repo: repo
  } do
    spec =
      Sandbox.build(Map.put(inp(dir, %{"write" => ["#{repo}/lib/**", "#{repo}/test/**"], "commit" => true}), :argv, []))

    git = real(Path.join(repo, ".git"))
    assert git in spec.rw
    refute git in spec.ro_overlays
    assert Path.join(git, "hooks") in spec.ro_overlays
    assert Path.join(git, "config") in spec.ro_overlays
    # without commit the other repo's .git stays read-only
    spec2 = Sandbox.build(Map.put(inp(dir, %{"write" => ["#{repo}/lib/**"]}), :argv, []))
    refute git in spec2.rw
  end

  test "(c) commit: true on a polianka tree grants its admin dir and the whole common .git, hooks and config read-only",
       %{
         dir: dir,
         repo: repo
       } do
    wt = Path.join(repo, "dev/worktrees/x")
    gd = Path.join(repo, ".git/worktrees/x")
    common = Path.join(repo, ".git")
    File.mkdir_p!(Path.join(wt, "lib"))
    File.mkdir_p!(gd)
    File.write!(Path.join(wt, ".git"), "gitdir: #{gd}\n")
    File.write!(Path.join(gd, "commondir"), "../..\n")
    File.write!(Path.join(gd, "HEAD"), "ref: refs/heads/polianka/wt/t1/x\n")
    spec = Sandbox.build(Map.put(inp(dir, %{"write" => ["#{wt}/lib/**"], "commit" => true}), :argv, []))
    assert real(common) in spec.rw
    assert Path.join(common, "hooks") in spec.ro_overlays
    assert Path.join(common, "config") in spec.ro_overlays
    # without commit nothing of the common dir is writable
    spec2 = Sandbox.build(Map.put(inp(dir, %{"write" => ["#{wt}/lib/**"]}), :argv, []))
    refute Enum.any?(spec2.rw, &String.starts_with?(&1, common))
  end

  test "(c) a real repo and worktree: refs, packed-refs and lock paths are all under a writable bind", %{
    dir: dir
  } do
    r = Path.join(dir, "real")
    File.mkdir_p!(r)
    git = fn cwd, args -> {_, 0} = System.cmd("git", args, cd: cwd, stderr_to_stdout: true, env: [{"GIT_DIR", nil}]) end
    git.(r, ~w(init -q -b main))
    git.(r, ~w(-c user.name=t -c user.email=t@t commit -q --allow-empty -m init))
    wt = Path.join(r, "dev/worktrees/w")
    git.(r, ["worktree", "add", "-q", "-b", "polianka/wt/t1/w", wt])
    File.mkdir_p!(Path.join(wt, "lib"))
    File.write!(Path.join(r, ".git/packed-refs"), "# pack-refs with: peeled fully-peeled sorted \n")

    spec = Sandbox.build(Map.put(inp(dir, %{"write" => ["#{wt}/lib/**"], "commit" => true}), :argv, []))

    common = real(Path.join(r, ".git"))

    writable? = fn p ->
      Enum.any?(spec.rw, &(p == &1 or String.starts_with?(p, &1 <> "/"))) and
        not Enum.any?(spec.ro_overlays, &(p == &1 or String.starts_with?(p, &1 <> "/")))
    end

    gd = Path.join(common, "worktrees/w")

    for p <- [
          "packed-refs",
          "packed-refs.lock",
          "refs/heads/polianka/wt/t1/w.lock",
          "refs/heads/main.lock",
          "refs/heads/polianka/wt/other/x",
          "logs/refs/heads/main",
          "objects/ab/new",
          "worktrees/w/index.lock",
          "worktrees/w/HEAD.lock"
        ],
        do: assert(writable?.(Path.join(common, p)), "#{p} must be writable")

    assert writable?.(Path.join(real(gd), "index.lock"))
    refute writable?.(Path.join(common, "hooks/pre-commit"))
    refute writable?.(Path.join(common, "config"))
    assert Path.join(common, "hooks") in spec.ro_overlays
  end

  test "a granted .git/** is writable: no read-only overlay covers a grant (the index.lock bug)", %{
    dir: dir,
    repo: repo
  } do
    spec = Sandbox.build(Map.put(inp(dir, %{"write" => ["#{repo}/lib/**", "#{repo}/.git/**"]}), :argv, []))
    git = Path.join(repo, ".git")
    assert git in spec.rw
    refute git in spec.ro_overlays
    # its binds: no ro-bind of .git after the rw bind
    refute Enum.any?(spec.binds, &(&1.op == "ro-bind" and &1.dst == git))
  end

  test "a grant inside a read-only overlay is bound again on top of it", %{dir: dir} do
    dev = Path.join(dir, "topic/dev")
    File.mkdir_p!(Path.join(dev, "out"))
    spec = Sandbox.build(Map.put(inp(dir, %{"write" => ["**", Path.join(dev, "out")]}), :argv, []))
    assert dev in spec.ro_overlays
    i_ro = Enum.find_index(spec.binds, &(&1.op == "ro-bind" and &1.dst == dev))
    i_rw = Enum.find_index(spec.binds, &(&1.op == "bind" and &1.dst == Path.join(dev, "out") and &1.why =~ "granted"))
    assert i_ro && i_rw && i_rw > i_ro
  end

  test "a write grant nested in another grant is created when missing: polianka-exec fails on a missing --rw path", %{
    dir: dir
  } do
    wt = Path.join(dir, "topic")
    nested = Path.join(wt, "dev/specs")
    refute File.exists?(nested)
    inp = inp(dir, %{"write" => ["**", "dev/specs/**"]}, landlock: "/x/polianka-exec")
    spec = Daemon.sandbox_spec(inp, ["/bin/jc"], Path.join(dir, "run"))
    assert File.dir?(nested)
    # every --rw/--nodelete argument of the Landlock prefix exists on disk
    paths =
      spec.argv
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.filter(fn [f, _] -> f in ["--rw", "--nodelete"] end)
      |> Enum.map(&List.last/1)

    assert nested in paths
    for p <- paths, do: assert(File.exists?(p), "missing #{p}")
  end

  describe "(a) a live daemon whose sandbox spec differs is never reused" do
    setup %{dir: dir, run: run} do
      old = inp(dir, %{"write" => ["#{dir}/repo/lib/**"]})
      Daemon.sandbox_spec(old, ["/bin/jc"], run)
      :ok
    end

    test "stale_sandbox: names the missing grant; same access or no respec or another owner: nil", %{
      dir: dir,
      run: run,
      repo: repo
    } do
      new = inp(dir, %{"write" => ["#{repo}/lib/**", "#{repo}/.git/**"]})
      assert Daemon.stale_sandbox(run: run, sandbox: new, respec: true) =~ ".git"
      assert Daemon.stale_sandbox(run: run, sandbox: inp(dir, %{"write" => ["#{repo}/lib/**"]}), respec: true) == nil
      assert Daemon.stale_sandbox(run: run, sandbox: new) == nil
      assert Daemon.stale_sandbox(run: run, sandbox: Map.put(new, :session, "other"), respec: true) == nil
    end

    test "a tree of the topic made or removed since the launch is no stale sandbox; another read-only change is", %{
      dir: dir,
      run: run,
      repo: repo
    } do
      tree = fn name ->
        wt = Path.join(repo, "dev/worktrees/#{name}")
        gd = Path.join(repo, ".git/worktrees/#{name}")
        File.mkdir_p!(Path.join(wt, "lib"))
        File.mkdir_p!(gd)
        File.write!(Path.join(wt, ".git"), "gitdir: #{gd}\n")
        File.write!(Path.join(gd, "commondir"), "../..\n")
        File.write!(Path.join(gd, "gitdir"), Path.join(wt, ".git") <> "\n")
        File.write!(Path.join(gd, "polianka-owner"), "session s9\ntopic T\n")
        {wt, gd}
      end

      access = %{"write" => ["#{repo}/lib/**"], "commit" => true}
      at = fn -> inp(dir, access, worktree_topic: "T") end
      {wt_a, gd_a} = tree.("a")
      Daemon.sandbox_spec(at.(), ["/bin/jc"], run)
      rec = JSON.decode!(File.read!(Path.join(run, "sandbox.json")))
      assert Path.join(gd_a, "commondir") in rec["ro_overlays"]
      assert Daemon.stale_sandbox(run: run, sandbox: at.(), respec: true) == nil

      # the spare-tree pool makes a tree: its pointers join the wanted overlays, the live sandbox is still current
      {_, gd_b} = tree.("b")
      assert Path.join(gd_b, "commondir") in Sandbox.build(Map.put(at.(), :argv, [])).ro_overlays
      assert Daemon.stale_sandbox(run: run, sandbox: at.(), respec: true) == nil

      # a tree is removed: its recorded pointers are gone
      File.rm_rf!(wt_a)
      File.rm_rf!(gd_a)
      assert Daemon.stale_sandbox(run: run, sandbox: at.(), respec: true) == nil

      # a read-only overlay the live sandbox lacks, or one it has that is no longer wanted, still relaunches
      hooks = Path.join(repo, ".git/hooks")
      assert hooks in rec["ro_overlays"]
      drop = Map.update!(rec, "ro_overlays", &List.delete(&1, hooks))
      File.write!(Path.join(run, "sandbox.json"), JSON.encode!(drop))
      assert Daemon.stale_sandbox(run: run, sandbox: at.(), respec: true) == "read-only overlays"
      extra = Map.update!(rec, "ro_overlays", &[Path.join(repo, "lib") | &1])
      File.write!(Path.join(run, "sandbox.json"), JSON.encode!(extra))
      assert Daemon.stale_sandbox(run: run, sandbox: at.(), respec: true) == "read-only overlays"

      # a recorded read-only path that no longer exists protects nothing: it is no reason to relaunch
      vanished = Map.update!(rec, "ro_overlays", &[Path.join(dir, "gone/config") | &1])
      File.write!(Path.join(run, "sandbox.json"), JSON.encode!(vanished))
      assert Daemon.stale_sandbox(run: run, sandbox: at.(), respec: true) == nil
    end

    test "ensure (resume/restart) with a stale spec reaps and relaunches; a matching spec is reused", %{
      dir: dir,
      run: run,
      repo: repo
    } do
      me = self()

      base = [
        run: run,
        respec: true,
        probe_fun: fn _, _ -> :up end,
        lock_retries: 1,
        reap_fun: fn r -> send(me, {:reap, r}) end,
        launch_fun: fn o ->
          send(me, {:launch, o[:sandbox]})
          {:ok, :launched}
        end
      ]

      new = inp(dir, %{"write" => ["#{repo}/lib/**", "#{repo}/.git/**"]})
      assert Daemon.ensure(base ++ [sandbox: new]) == {:ok, :respec}
      assert_received {:reap, ^run}
      assert_received {:launch, ^new}
      assert Daemon.ensure(base ++ [sandbox: inp(dir, %{"write" => ["#{repo}/lib/**"]})]) == {:ok, :reused}
      refute_received {:reap, _}
      # a missing sandbox.json (pre-sandbox daemon) is relaunched too
      File.rm!(Path.join(run, "sandbox.json"))
      assert Daemon.ensure(base ++ [sandbox: new]) == {:ok, :respec}
    end
  end

  describe "(b) access pending until applied" do
    test "notice text and the projection flag" do
      assert Polianka.Edge.Runtime.access_added(%{"write" => ["lib/**"]}, %{
               "write" => ["lib/**", ".git/**"],
               "commit" => true
             }) == [".git/**", "commit"]

      assert Polianka.Edge.Runtime.applied_notice([".git/**"]) == "access applied: .git/**"
      assert PoliankaWeb.Sidebar.access_pending?(%{"sandbox" => %{"access_pending" => true}})
      assert PoliankaWeb.Sidebar.access_pending?(%{"sandbox" => ~s({"access_pending":true})})
      refute PoliankaWeb.Sidebar.access_pending?(%{"sandbox" => %{"access_pending" => false}})
      refute PoliankaWeb.Sidebar.access_pending?(%{})
    end
  end
end
