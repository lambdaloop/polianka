defmodule Polianka.SandboxTest do
  # ported from polianka/ext/test/sandbox.test.ts
  use ExUnit.Case, async: true
  alias Polianka.Sandbox

  setup do
    base = Path.join(System.tmp_dir!(), "pe-sbx-#{System.unique_integer([:positive])}") |> tap(&File.mkdir_p!/1)
    base = Polianka.Guard.Paths.os_realpath(base)
    home = Path.join(base, "home")
    repo = Path.join(base, "repo")

    for d <- [home, Path.join(home, ".config/polianka"), repo, Path.join(repo, "dev/topics"), Path.join(repo, "src")],
        do: File.mkdir_p!(d)

    # the jcode home is a symlink (the S11 gotcha)
    real_jh = Path.join(base, "elsewhere/jhome")
    File.mkdir_p!(real_jh)
    File.ln_s!(real_jh, Path.join(home, ".jh"))
    on_exit(fn -> File.rm_rf(base) end)
    l = %{base: base, home: home, repo: repo, real_jh: real_jh}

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
            config_dir: Path.join(home, ".config/polianka"),
            host_rw: [Path.join(home, ".jh")],
            argv: ["jcode", "api-bridge"]
          },
          extra
        )
      )
    end

    {:ok, l: l, mk: mk}
  end

  defp acc(o), do: Map.merge(%{write: [], data_write: [], commit: false}, o)

  test "read-only access: realpath binds, parent-first, token mask, private tmp, no --die-with-parent", %{l: l, mk: mk} do
    s = mk.(%{access: acc(%{data_write: [Path.join(l.base, "data/runs") <> "/**"]})})
    assert s.profile == "code_ro"
    assert l.real_jh in s.rw, "jcode home bound by its realpath"
    refute Enum.any?(s.rw, &String.contains?(&1, "/home/.jh")), "no symlinked destinations"
    refute Path.join(l.repo, "dev") in s.rw
    refute l.repo in s.rw

    assert Enum.sort(s.mkdir) ==
             Enum.sort([
               Path.join(l.base, "data/runs"),
               Path.join(l.base, "ptmp"),
               Path.join(l.base, "ptmp/xdg-runtime")
             ])

    a = s.argv
    i = fn x -> Enum.find_index(a, &(&1 == x)) end
    assert hd(a) == "bwrap"
    assert Enum.slice(a, 1, 3) == ["--ro-bind", "/", "/"]
    assert ["--tmpfs", "/dev/shm"] == Enum.slice(a, i.("--tmpfs"), 2), "private /dev/shm after the real /dev"
    assert Enum.slice(a, i.("--dev-bind"), 3) == ["--dev-bind", "/dev", "/dev"]
    assert Path.join(l.home, ".config/polianka") in a
    assert "--share-net" in a and "--new-session" in a
    refute "--die-with-parent" in a
    assert Enum.at(a, i.("--") + 1) == "jcode"
    assert s.argv_sha =~ ~r/^sha256:[0-9a-f]{64}$/
    assert mk.(%{access: acc(%{data_write: [Path.join(l.base, "data/runs") <> "/**"]})}).argv_sha == s.argv_sha
    assert Sandbox.describe(s) =~ "token mask"
  end

  test "write globs bind their static prefix, commit adds .git, grants never refused", %{l: l, mk: mk} do
    assert l.home in mk.(%{access: acc(%{data_write: [l.home]})}).rw
    assert Path.join(l.home, ".config/polianka") in mk.(%{extra_rw: [Path.join(l.home, ".config/polianka")]}).rw
    File.mkdir_p!(Path.join(l.repo, ".git"))
    File.mkdir_p!(Path.join(l.repo, "src/calib"))
    File.write!(Path.join(l.repo, "README.md"), "x")
    n = mk.(%{access: acc(%{write: ["src/calib/**", "README.md", "notebooks/new.ipynb"]})})
    assert n.profile == "code_rw"
    assert Path.join(l.repo, "src/calib") in n.rw
    assert Path.join(l.repo, "README.md") in n.rw, "an existing file binds itself"
    assert Path.join(l.repo, "notebooks") in n.rw, "a missing file binds its parent dir"
    refute l.repo in n.rw or Path.join(l.repo, ".git") in n.rw
    assert Path.join(l.repo, ".git") in mk.(%{access: acc(%{write: ["src/calib/**"], commit: true})}).rw
    all = mk.(%{access: acc(%{write: ["**"]})})
    assert l.repo in all.rw
    refute Path.join(l.repo, "dev") in all.rw, "dev/ folded into the checkout bind"
    assert Path.join(l.repo, ".git") in all.ro_overlays
    assert Path.join(l.repo, "dev") in all.ro_overlays, "topic dev/ read-only inside a broad write"
    refute Path.join(l.repo, ".git") in mk.(%{access: acc(%{write: ["**"], commit: true})}).ro_overlays
    c = mk.(%{access: acc(%{write: ["**"], commit: true})})
    File.mkdir_p!(Path.join(l.repo, ".git/hooks"))
    c2 = mk.(%{access: acc(%{write: ["**"], commit: true})})
    assert Path.join(l.repo, ".git/hooks") in c2.ro_overlays
    assert c.argv_sha != c2.argv_sha
    File.mkdir_p!(Path.join(l.repo, ".pi/polianka"))
    assert Path.join(l.repo, ".pi") in mk.(%{access: acc(%{write: ["**"]})}).ro_overlays
    # unless the session's home lives there
    refute Path.join(l.repo, ".pi") in mk.(%{
             access: acc(%{write: ["**"]}),
             host_rw: [Path.join(l.repo, ".pi/sessions/s_1")]
           }).ro_overlays

    assert n.inputs.access["write"] == ["src/calib/**", "README.md", "notebooks/new.ipynb"]
    assert n.argv_sha != mk.(%{}).argv_sha
  end

  test "linked worktree commits through its gitdir and the whole common dir, hooks and config read-only", %{
    l: l,
    mk: mk
  } do
    gd = Path.join(l.base, "main/.git/worktrees/w")
    common = Path.join(l.base, "main/.git")
    File.mkdir_p!(gd)
    File.write!(Path.join(gd, "commondir"), "../..")
    File.write!(Path.join(gd, "HEAD"), "ref: refs/heads/polianka/wt/t1/w\n")
    File.write!(Path.join(l.repo, ".git"), "gitdir: #{gd}\n")
    File.mkdir_p!(Path.join(common, "objects"))
    File.mkdir_p!(Path.join(common, "refs/heads/polianka/wt/t1"))
    File.mkdir_p!(Path.join(common, "hooks"))
    File.write!(Path.join(common, "config"), "")
    s = mk.(%{access: acc(%{write: ["src/**"], commit: true})})
    assert Enum.any?(s.rw, &Polianka.Guard.Paths.inside?(gd, &1))
    assert common in s.rw
    assert Path.join(common, "hooks") in s.ro_overlays
    assert Path.join(common, "config") in s.ro_overlays
    refute l.repo in s.rw
  end

  @tag :bwrap
  test "bwrap run: write path and scratch writable, rest of the checkout and dev/ read-only, token masked", %{
    l: l,
    mk: mk
  } do
    if Sandbox.probe(l.repo).ok do
      File.mkdir_p!(Path.join(l.repo, "src/ok"))
      scratch = Path.join(l.repo, "dev/sessions/me")
      File.write!(Path.join(l.home, ".config/polianka/token"), "SECRET")

      sh =
        "touch '#{scratch}/r.json' && touch '#{l.repo}/src/ok/yes' && (touch '#{l.repo}/src/bad' 2>/dev/null && echo WROTE || echo RO) " <>
          "&& (touch '#{l.repo}/dev/x' 2>/dev/null && echo DEVW || echo DEVRO) && cat '#{l.home}/.config/polianka/token' 2>&1 | head -1"

      s = mk.(%{access: acc(%{write: ["src/ok/**"]}), scratch_dir: scratch, argv: ["sh", "-c", sh]})
      for d <- s.mkdir, do: File.mkdir_p!(d)
      {out, 0} = System.cmd(hd(s.argv), tl(s.argv), stderr_to_stdout: true)
      assert File.exists?(Path.join(scratch, "r.json"))
      assert File.exists?(Path.join(l.repo, "src/ok/yes"))
      assert out =~ "RO" and out =~ "DEVRO"
      refute out =~ "SECRET"
    end
  end

  test "network off, credential masks, landlock wrapper and egress prelude", %{l: l, mk: mk} do
    for d <- [".ssh", ".config/gh"], do: File.mkdir_p!(Path.join(l.home, d))
    File.write!(Path.join(l.home, ".netrc"), "x")

    s =
      mk.(%{
        access: acc(%{write: [Path.join(l.repo, "src") <> "/**"], data_write: [Path.join(l.base, "data") <> "/**"]}),
        user_home: l.home,
        landlock: "/opt/polianka-exec",
        net_args: ["--unshare-net", "--bind", "/r/egress.sock", "/r/egress.sock"],
        net_env: %{"HTTPS_PROXY" => "http://127.0.0.1:18080"},
        prelude: "socat x y & exec \"$@\""
      })

    a = s.argv
    refute "--share-net" in s.flags
    assert "--unshare-net" in s.flags
    assert Enum.join(a, " ") =~ "--setenv HTTPS_PROXY http://127.0.0.1:18080"
    assert Path.join(l.home, ".ssh") in s.masked
    assert Path.join(l.home, ".netrc") in s.masked
    [_, cmd] = Enum.split_while(a, &(&1 != "--")) |> then(fn {_, rest} -> [nil, tl(rest)] end)
    assert hd(cmd) == "/opt/polianka-exec"
    assert s.landlock
    {ll, rest} = Enum.split_while(cmd, &(&1 != "--"))
    assert "--nodelete" in ll
    assert Enum.take(tl(rest), 2) == ["sh", "-c"]
    assert List.last(a) == "api-bridge"
  end

  test "without net args the session keeps the host network and no landlock wrapper", %{mk: mk} do
    s = mk.(%{})
    assert "--share-net" in s.flags
    refute s.landlock
    {_, ["--" | cmd]} = Enum.split_while(s.argv, &(&1 != "--"))
    assert cmd == ["jcode", "api-bridge"]
  end

  test "every session gets its private tmp at /tmp; writable paths under /tmp are bound on top of it", %{l: l, mk: mk} do
    s = mk.(%{})
    a = s.argv
    binds = for {"--bind", n} <- Enum.zip(a, Enum.drop(a, 1) |> Enum.with_index()), do: n
    ti = Enum.find_index(a, &(&1 == "/tmp")) - 2
    assert Enum.slice(a, ti, 3) == ["--bind", Path.join(l.base, "ptmp"), "/tmp"]

    for {p, idx} <- binds,
        String.starts_with?(p, "/tmp/"),
        Enum.at(a, idx + 2) == p,
        do: assert(idx > ti, "#{p} bound after /tmp")

    assert Enum.at(a, Enum.find_index(a, &(&1 == "TMPDIR")) + 1) == "/tmp"
    assert s.effective.tmp == %{host: Path.join(l.base, "ptmp"), inside: "/tmp"}
  end

  test "the broker maps /tmp request paths onto the session's private tmp" do
    t = "/tmp/pe-adopt/r1/tmp"
    assert Polianka.Broker.Glue.map_tmp("/tmp/x/y", t) == "/tmp/pe-adopt/r1/tmp/x/y"
    assert Polianka.Broker.Glue.map_tmp("/tmp", t) == t
    assert Polianka.Broker.Glue.map_tmp(t <> "/z", t) == t <> "/z"
    assert Polianka.Broker.Glue.map_tmp("/data/x", t) == "/data/x"
    assert Polianka.Broker.Glue.map_tmp("/tmp/x", nil) == "/tmp/x"
  end

  test "an unreadable ancestor .git (root-owned 0500 /groups/.git) is no repo: never bound", %{l: l, mk: mk} do
    outside = Path.join(l.base, "groups")
    data = Path.join(outside, "lab/mouse")
    File.mkdir_p!(data)
    bad = Path.join(outside, ".git")
    File.mkdir_p!(bad)
    File.chmod!(bad, 0o000)
    on_exit(fn -> File.chmod(bad, 0o700) end)
    s = mk.(%{access: acc(%{data_write: [data], write: [data], commit: true})})
    refute Enum.any?(s.rw, &String.ends_with?(&1, "groups/.git"))
    assert data in s.rw
    File.chmod!(bad, 0o700)
    s = mk.(%{access: acc(%{data_write: [data], write: [data], commit: true})})
    assert bad in s.rw
  end
end
