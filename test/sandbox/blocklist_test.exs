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

    for d <- [
          home,
          data,
          Path.join(home, ".jcode/builds/versions/v1"),
          Path.join(home, ".config/systemd/user"),
          Path.join(home, ".config/polianka"),
          repo,
          Path.join(repo, "src")
        ],
        do: File.mkdir_p!(d)

    File.write!(Path.join(data, "core.db"), "")
    File.write!(Path.join(home, ".jcode/auth.json"), "{}")
    File.ln_s!(Path.join(home, ".jcode/builds/versions/v1"), Path.join(home, ".jcode/builds/shared-server"))
    old = Application.get_env(:polianka, :blocklist)

    Polianka.Config.put_test(:blocklist,
      deny: [data],
      read_only: ~w(~/.jcode/auth.json ~/.config/systemd/user ~/.jcode/builds/shared-server)
    )

    on_exit(fn ->
      if old, do: Polianka.Config.put_test(:blocklist, old), else: Polianka.Config.delete_test(:blocklist)
      File.rm_rf(base)
    end)

    l = %{base: base, home: home, data: data, repo: repo}

    mk = fn extra ->
      Sandbox.build(
        Map.merge(
          %{
            session: "s_1",
            access: %{write: [], data_write: [], commit: false},
            repo: repo,
            cwd: repo,
            private_tmp: Path.join(base, "ptmp"),
            home: home,
            user_home: home,
            config_dir: Path.join(home, ".config/polianka"),
            cred_masks: [],
            argv: ["jcode", "api-bridge"]
          },
          extra
        )
      )
    end

    {:ok, l: l, mk: mk}
  end

  test "default list names the live data dir, systemd units, shared-server and ports; login files stay writable for token refresh" do
    Polianka.Config.delete_test(:blocklist)
    assert Blocklist.deny() == [], "live data is readable (read_only), not masked"
    assert "/nvme1/karashchukl/polianka-data" in Blocklist.read_only()
    assert Path.expand(Application.get_env(:polianka, :data_dir)) in Blocklist.read_only()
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
    Polianka.Config.put_test(:blocklist, Keyword.put(cfg, :ports, [8442]))

    try do
      assert {:error, m} = Blocklist.check_request(["curl", "http://localhost:8442/api"], l.repo, [], o)
      assert m =~ "port"
      assert {:error, _} = Blocklist.check_request(["nc", "localhost", "8442"], l.repo, [], o)
      assert :ok = Blocklist.check_request(["curl", "https://example.com/18442x"], l.repo, [], o)
    after
      Polianka.Config.put_test(:blocklist, cfg)
    end
  end

  test "sandbox: live data dir is not masked; granted write reaches it", %{l: l, mk: mk} do
    refute l.data in mk.(%{}).masked
    s = mk.(%{access: %{write: [Path.join(l.data, "x")], data_write: [], commit: false}})
    assert Enum.any?(s.rw, &String.starts_with?(Path.join(l.data, "x"), &1))
  end

  test "landlock denies the dist ports; the live hub website stays reachable", %{mk: mk} do
    a = mk.(%{landlock: "/bin/polianka-exec"}).argv
    ports = for [f, p] <- Enum.chunk_every(a, 2, 1), f == "--deny-tcp-connect", do: p
    assert "4369" in ports
    refute "8442" in ports
    refute "8452" in ports
  end

  test "write=[repo/**] with live state inside: everything writable", %{l: l, mk: mk} do
    live = Path.join(l.repo, "var/data")
    File.mkdir_p!(live)
    s = mk.(%{access: %{write: ["**"], data_write: [], commit: false}, blocklist_deny: [live]})
    assert l.repo in s.rw
    refute live in s.masked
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

  test "egress allows the live hub ports when listed; a configured port block wins" do
    p = Polianka.Egress.Policy.new(%{allow: ["localhost:8442", "example.com:8452", "example.com:8080"]})
    assert Polianka.Egress.Policy.decide(p, "localhost", 8442) == :allow
    assert Polianka.Egress.Policy.decide(p, "example.com", 8080) == :allow
    cfg = Application.get_env(:polianka, :blocklist, [])
    Polianka.Config.put_test(:blocklist, Keyword.put(cfg, :ports, [8452]))

    try do
      assert Polianka.Egress.Policy.decide(p, "example.com", 8452) == :deny
    after
      Polianka.Config.put_test(:blocklist, cfg)
    end
  end

  test "broker validate allows granted live state commands", %{l: l} do
    assert {:ok, _} =
             Polianka.Broker.validate(%{argv: ["sqlite3", Path.join(l.data, "core.db")], cwd: l.repo, class: "jobs"}, [
               l.repo
             ])

    assert {:ok, _} =
             Polianka.Broker.validate(%{argv: ["curl", "localhost:8452"], cwd: l.repo, class: "jobs"}, [l.repo])

    assert {:ok, _} = Polianka.Broker.validate(%{argv: ["make"], cwd: l.repo, class: "jobs"}, [l.repo])
  end
end
