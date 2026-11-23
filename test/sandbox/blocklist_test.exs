defmodule Polianka.Sandbox.BlocklistTest do
  # app env :blocklist is global
  use ExUnit.Case, async: false
  alias Polianka.Sandbox
  alias Polianka.Sandbox.Blocklist

  setup do
    base = Path.join(System.tmp_dir!(), "pe-bl-#{System.unique_integer([:positive])}") |> tap(&File.mkdir_p!/1)
    base = Polianka.Guard.Paths.os_realpath(base)
    home = Path.join(base, "home")
    data = Path.join(base, "live-data")
    repo = Path.join(base, "repo")
    for d <- [home, data, Path.join(home, ".jcode/builds/versions/v1"), Path.join(home, ".config/systemd/user"),
              Path.join(home, ".config/polianka"), repo, Path.join(repo, "src")], do: File.mkdir_p!(d)
    File.write!(Path.join(data, "core.db"), "")
    File.write!(Path.join(home, ".jcode/auth.json"), "{}")
    File.ln_s!(Path.join(home, ".jcode/builds/versions/v1"), Path.join(home, ".jcode/builds/shared-server"))
    old = Application.get_env(:polianka, :blocklist)
    Application.put_env(:polianka, :blocklist,
      deny: [data], read_only: ~w(~/.jcode/auth.json ~/.config/systemd/user ~/.jcode/builds/shared-server))
    on_exit(fn ->
      if old, do: Application.put_env(:polianka, :blocklist, old), else: Application.delete_env(:polianka, :blocklist)
      File.rm_rf(base)
    end)
    l = %{base: base, home: home, data: data, repo: repo}
    mk = fn extra ->
      Sandbox.build(Map.merge(%{session: "s_1", access: %{write: [], data_write: [], commit: false}, repo: repo, cwd: repo,
                                private_tmp: Path.join(base, "ptmp"), home: home, user_home: home,
                                config_dir: Path.join(home, ".config/polianka"), cred_masks: [],
                                argv: ["jcode", "api-bridge"]}, extra))
    end
    {:ok, l: l, mk: mk}
  end

  test "default list names the live data dir, systemd units, shared-server and ports; login files stay writable for token refresh" do
    Application.delete_env(:polianka, :blocklist)
    assert "/nvme1/karashchukl/polianka-data" in Blocklist.deny()
    assert Path.expand(Application.get_env(:polianka, :data_dir)) in Blocklist.deny()
    ro = Blocklist.read_only(user_home: "/h")
    for p <- ~w(/h/.config/systemd/user /h/.jcode/builds/shared-server), do: assert(p in ro)
    for p <- ~w(/h/.jcode/auth.json /h/.jcode/openai-auth.json /h/.claude/.credentials.json), do: refute(p in ro)
    assert Blocklist.ports() == [], "sessions may read the live hub website"
  end

  test "check: inside or containing an entry is blocked, read-only kind reported", %{l: l} do
    o = [user_home: l.home]
    assert {:blocked, :deny, _} = Blocklist.check(Path.join(l.data, "core.db"), o)
    assert {:blocked, :deny, _} = Blocklist.check(l.base, o), "a parent would reach it"
    assert :ok = Blocklist.check(l.base, Keyword.put(o, :contains, false))
    assert {:blocked, :read_only, _} = Blocklist.check(Path.join(l.home, ".jcode/auth.json"), o)
    assert {:blocked, :read_only, _} = Blocklist.check(Path.join(l.home, ".config/systemd/user/x.service"), o)
    assert {:blocked, :read_only, _} = Blocklist.check(Path.join(l.home, ".jcode/builds/shared-server"), o)
    assert :ok = Blocklist.check(Path.join(l.repo, "src"), o)
    assert :ok = Blocklist.check_read(Path.join(l.home, ".jcode/auth.json"), o), "auth files stay readable"
    assert {:blocked, :deny, _} = Blocklist.check_read(Path.join(l.data, "core.db"), o)
  end

  test "check follows symlinks into the data dir", %{l: l} do
    link = Path.join(l.repo, "sneaky")
    File.ln_s!(l.data, link)
    assert {:blocked, :deny, _} = Blocklist.check(Path.join(link, "core.db"), user_home: l.home)
  end

  test "check_request: cwd, paths, path args and live ports", %{l: l} do
    o = [user_home: l.home]
    assert :ok = Blocklist.check_request(["make", "test"], l.repo, [], o)
    assert {:error, _} = Blocklist.check_request(["ls"], l.data, [], o)
    assert {:error, m} = Blocklist.check_request(["sqlite3", Path.join(l.data, "core.db")], l.repo, [], o)
    assert m =~ "live state"
    assert {:error, _} = Blocklist.check_request(["cp", "x", "--out=#{l.data}/y"], l.repo, [], o)
    assert {:error, _} = Blocklist.check_request(["rm", "-rf", "../live-data"], l.repo, [], o)
    assert {:error, _} = Blocklist.check_request(["rm"], l.repo, [l.data], o)
    # the live hub website is readable by default
    assert :ok = Blocklist.check_request(["curl", "http://localhost:8442/api"], l.repo, [], o)
    assert :ok = Blocklist.check_request(["nc", "localhost", "8452"], l.repo, [], o)
    # a configured port block still works
    cfg = Application.get_env(:polianka, :blocklist, [])
    Application.put_env(:polianka, :blocklist, Keyword.put(cfg, :ports, [8442]))
    try do
      assert {:error, m} = Blocklist.check_request(["curl", "http://localhost:8442/api"], l.repo, [], o)
      assert m =~ "port"
      assert {:error, _} = Blocklist.check_request(["nc", "localhost", "8442"], l.repo, [], o)
      assert :ok = Blocklist.check_request(["curl", "https://example.com/18442x"], l.repo, [], o)
    after
      Application.put_env(:polianka, :blocklist, cfg)
    end
  end

  test "sandbox: deny dirs masked EACCES (perms 0000, 0111 when a bind lives inside)", %{l: l, mk: mk} do
    s = mk.(%{})
    a = s.argv
    i = Enum.find_index(a, &(&1 == l.data))
    assert Enum.slice(a, i - 3, 4) == ["--perms", "0000", "--tmpfs", l.data]
    assert l.data in s.masked
    cfg = Path.join(l.home, ".config/polianka")
    j = Enum.find_index(a, &(&1 == cfg))
    assert Enum.slice(a, j - 3, 3) == ["--perms", "0000", "--tmpfs"], "token mask fails loudly too"
    # the session's own run dir lives in the data dir: mask stays traversable, not listable
    run = Path.join(l.data, "edge/run/s_1")
    File.mkdir_p!(run)
    s2 = mk.(%{host_rw: [run]})
    a2 = s2.argv
    assert ["--perms", "0111", "--tmpfs", l.data] in Enum.chunk_every(a2, 4, 1), "0111 over a dir with a replayed bind"
    assert Enum.any?(s2.binds, &(&1.op == "bind" and &1.dst == run))
  end

  test "sandbox: agent write into live state refused; read-only entries overlay writable parents", %{l: l, mk: mk} do
    assert_raise Sandbox.Error, ~r/live state/, fn -> mk.(%{access: %{write: [Path.join(l.data, "x")], data_write: [], commit: false}}) end
    s0 = mk.(%{extra_rw: [l.base]})
    assert l.data in s0.masked, "a parent of live state is writable, the live state itself masked"
    s = mk.(%{extra_rw: [Path.join(l.home, ".jcode"), Path.join(l.home, ".config")]})
    assert Path.join(l.home, ".jcode/auth.json") in s.ro_overlays
    assert Path.join(l.home, ".config/systemd/user") in s.ro_overlays
    assert Path.join(l.home, ".jcode/builds") in s.ro_overlays, "symlink overlays its parent (cannot be repointed)"
    refute Path.join(l.home, ".jcode/auth.json") in mk.(%{}).ro_overlays, "no overlay needed when nothing writable covers it"
  end

  test "landlock denies the dist ports; the live hub website stays reachable", %{mk: mk} do
    a = mk.(%{landlock: "/bin/polianka-exec"}).argv
    ports = for [f, p] <- Enum.chunk_every(a, 2, 1), f == "--deny-tcp-connect", do: p
    assert "4369" in ports
    refute "8442" in ports
    refute "8452" in ports
  end

  test "write=[repo/**] with live state inside: repo writable, live state masked (not refused)", %{l: l, mk: mk} do
    live = Path.join(l.repo, "var/data")
    File.mkdir_p!(live)
    File.write!(Path.join(live, "core.db"), "")
    s = mk.(%{access: %{write: ["**"], data_write: [], commit: false}, blocklist_deny: [live]})
    assert l.repo in s.rw
    assert live in s.masked
    i = Enum.find_index(s.binds, &(&1.op == "bind" and &1.dst == l.repo))
    j = Enum.find_index(s.binds, &(&1.op == "tmpfs" and &1.dst == live))
    assert i && j && j > i, "mask mounted over the writable repo bind"
    refute Enum.any?(Enum.drop(s.binds, j + 1), &(&1.op == "bind" and String.starts_with?(&1.dst, live))), "never writable again"
    assert_raise Sandbox.Error, ~r/live state/, fn ->
      mk.(%{access: %{write: [Path.join(live, "x")], data_write: [], commit: false}, blocklist_deny: [live]}) end
  end

  test "build caches: existing caches in repo/cwd rw even with write false, profile stays code_ro", %{l: l, mk: mk} do
    for d <- ~w(_build deps var/build node_modules/.cache), do: File.mkdir_p!(Path.join(l.repo, d))
    s = mk.(%{})
    for d <- ~w(_build deps var/build node_modules/.cache), do: assert(Path.join(l.repo, d) in s.rw, d)
    refute Path.join(l.repo, "target") in s.rw, "missing caches are not created"
    refute Path.join(l.repo, "target") in s.mkdir
    refute Path.join(l.repo, ".pixi") in s.rw
    assert s.profile == "code_ro"
    assert Enum.any?(s.effective.always, &(&1.kind == :cache))
    assert mk.(%{build_caches: []}).rw |> Enum.all?(&(not String.starts_with?(&1, l.repo)))
    # another writable repo (has .git) gets its caches; a plain writable dir does not
    other = Path.join(l.base, "other")
    plain = Path.join(l.base, "plain")
    for d <- [Path.join(other, ".git"), Path.join(other, "target"), Path.join(plain, "target")], do: File.mkdir_p!(d)
    s2 = mk.(%{access: %{write: [other, plain], data_write: [], commit: false}})
    assert other in s2.rw
    caches = for a <- s2.effective.always, a.kind == :cache, do: a.path
    assert Path.join(other, "target") in caches
    refute Path.join(plain, "target") in caches
  end

  test "caches inside a blocklisted path are dropped", %{l: l, mk: mk} do
    File.mkdir_p!(Path.join(l.repo, "_build"))
    s = mk.(%{blocklist_deny: [Path.join(l.repo, "_build")]})
    refute Path.join(l.repo, "_build") in s.rw
  end

  test "egress allows the live hub ports when listed; a configured port block wins" do
    p = Polianka.Egress.Policy.new(%{allow: ["localhost:8442", "example.com:8452", "example.com:8080"]})
    assert Polianka.Egress.Policy.decide(p, "localhost", 8442) == :allow
    assert Polianka.Egress.Policy.decide(p, "example.com", 8080) == :allow
    cfg = Application.get_env(:polianka, :blocklist, [])
    Application.put_env(:polianka, :blocklist, Keyword.put(cfg, :ports, [8452]))
    try do
      assert Polianka.Egress.Policy.decide(p, "example.com", 8452) == :deny
    after
      Application.put_env(:polianka, :blocklist, cfg)
    end
  end

  test "broker validate refuses live state", %{l: l} do
    assert {:error, m} = Polianka.Broker.validate(%{argv: ["sqlite3", Path.join(l.data, "core.db")], cwd: l.repo, class: "jobs"}, [l.repo])
    assert m =~ "live state"
    assert {:ok, _} = Polianka.Broker.validate(%{argv: ["curl", "localhost:8452"], cwd: l.repo, class: "jobs"}, [l.repo])
    assert {:ok, _} = Polianka.Broker.validate(%{argv: ["make"], cwd: l.repo, class: "jobs"}, [l.repo])
  end
end
