defmodule Polianka.Sandbox.SecretsTest do
  # audit R1: hub secrets masked in every profile; still-open #5: no sandbox none for children
  use ExUnit.Case, async: false
  alias Polianka.Sandbox

  setup do
    base = Path.join(System.tmp_dir!(), "pe-sec-#{System.unique_integer([:positive])}-#{System.pid()}")
    File.mkdir_p!(base)
    base = Polianka.Guard.Paths.os_realpath(base)
    on_exit(fn -> File.rm_rf(base) end)
    uh = Path.join(base, "user")
    data = Path.join(base, "data")
    rt = Path.join(base, "rt")
    repo = Path.join(base, "repo")
    jhome = Path.join(data, "edge/home")
    run = Path.join(data, "edge/run/s1")
    other = Path.join(data, "edge/run/s2")

    for d <- [
          uh,
          rt,
          repo,
          jhome,
          run,
          other,
          Path.join(uh, ".jcode/builds"),
          Path.join(uh, ".claude"),
          Path.join(uh, ".codex"),
          Path.join(uh, ".local/share/opencode"),
          Path.join(uh, ".config/polianka")
        ],
        do: File.mkdir_p!(d)

    for f <- ~w(cookie secret_key_base edge_token core.db), do: File.write!(Path.join(data, f), "s")
    File.write!(Path.join(uh, ".jcode/auth.json"), "{}")
    File.write!(Path.join(uh, ".claude/.credentials.json"), "{}")
    File.write!(Path.join(uh, ".erlang.cookie"), "c")
    File.write!(Path.join(rt, "jcode.sock"), "")
    File.write!(Path.join(rt, "other.sock"), "")
    {:ok, b: %{base: base, uh: uh, data: data, rt: rt, repo: repo, jhome: jhome, run: run, other: other}}
  end

  defp inp(b, extra) do
    Map.merge(
      %{
        session: "s1",
        access: %{write: [], data_write: []},
        repo: b.repo,
        cwd: b.repo,
        private_tmp: Path.join(b.run, "tmp"),
        home: b.uh,
        user_home: b.uh,
        config_dir: Path.join(b.uh, ".config/polianka"),
        host_rw: [b.jhome, b.run],
        data_dir: b.data,
        runtime_dir: b.rt,
        argv: [Path.join(b.uh, ".jcode/builds/current/jcode"), "api-bridge"]
      },
      extra
    )
  end

  # the last mount whose target covers `p` decides what the sandbox sees there
  defp view(spec, p) do
    spec.binds
    |> Enum.filter(&(&1[:dst] && Polianka.Guard.Paths.inside?(p, &1.dst)))
    |> List.last()
  end

  defp hidden?(spec, p) do
    case view(spec, p) do
      %{op: "tmpfs"} -> true
      %{op: "ro-bind", src: "/dev/null"} -> true
      _ -> false
    end
  end

  for {name, access} <- [code_ro: %{write: [], data_write: []}, code_rw: %{write: ["src"], data_write: []}] do
    test "#{name}: live state visible, own home/run stay bound", %{b: b} do
      File.mkdir_p!(Path.join(b.repo, "src"))
      s = Sandbox.build(inp(b, %{access: unquote(Macro.escape(access))}))
      assert s.profile == unquote(to_string(name))

      # live state is not masked: access grants are the only rule (Lili 2026-11-23)
      for f <- ~w(cookie secret_key_base edge_token core.db), do: refute(hidden?(s, Path.join(b.data, f)), f)
      # model logins stay readable: the daemon in this sandbox needs them (its home links auth.json there)
      refute hidden?(s, Path.join(b.uh, ".jcode/auth.json"))
      refute hidden?(s, Path.join(b.uh, ".claude/.credentials.json"))
      refute hidden?(s, Path.join(b.uh, ".codex"))
      refute hidden?(s, Path.join(b.uh, ".local/share/opencode"))
      assert hidden?(s, Path.join(b.uh, ".erlang.cookie"))
      assert hidden?(s, Path.join(b.rt, "jcode.sock"))
      refute hidden?(s, Path.join(b.rt, "other.sock"))
      refute b.data in s.masked
      refute Enum.any?([Path.join(b.uh, ".jcode"), Path.join(b.uh, ".claude")], &(&1 in s.masked))

      # what the daemon itself needs comes back after the mask
      assert %{op: "bind", src: jh} = view(s, Path.join(b.jhome, "auth.json"))
      assert jh == b.jhome
      assert %{op: "bind"} = view(s, Path.join(b.run, "x"))
      refute hidden?(s, Path.join(b.uh, ".jcode/builds/current/jcode"))

      a = s.argv

      for v <- ~w(RELEASE_COOKIE SECRET_KEY_BASE POLIANKA_EDGE_TOKEN),
          do: assert(Enum.chunk_every(a, 2, 1) |> Enum.member?(["--unsetenv", v]))

      assert "--unshare-pid" in a, "hub /proc/<pid>/environ (RELEASE_COOKIE) invisible"
      refute Enum.member?(Enum.chunk_every(a, 2, 1), ["--tmpfs", b.data])
      assert Enum.member?(Enum.chunk_every(a, 3, 1), ["--bind", b.run, b.run])
    end
  end

  test "landlock denies epmd and the pinned dist range", %{b: b} do
    s = Sandbox.build(inp(b, %{landlock: "/x/polianka-exec"}))
    ports = for [f, p] <- Enum.chunk_every(s.argv, 2, 1), f == "--deny-tcp-connect", do: p
    assert "4369" in ports
    for p <- 4370..4379, do: assert(to_string(p) in ports)
    vm = File.read!(Path.expand("../../rel/vm.args.eex", __DIR__))
    assert vm =~ "inet_dist_listen_min 4370" and vm =~ "inet_dist_listen_max 4379"
    assert Sandbox.build(inp(b, %{landlock: "/x/pe", deny_tcp: []})).argv |> Enum.member?("--deny-tcp-connect") == false
  end

  test "env.sh chmods the cookie on every boot" do
    sh = File.read!(Path.expand("../../rel/env.sh.eex", __DIR__))
    [_, after_create] = String.split(sh, "fi\n", parts: 2)
    assert after_create =~ ~s(chmod 600 "$POLIANKA_DATA/cookie")
  end

  test "sandbox none refused for children unless allowed", %{b: b} do
    o = [id: "c1", run: b.run, cwd: b.repo, home: b.jhome, user_home: b.uh, access: %{"sandbox" => "none"}]
    assert_raise Sandbox.Error, ~r/refusing sandbox none/, fn -> Sandbox.Session.input(o) end
    assert_raise Sandbox.Error, fn -> Sandbox.Session.input(o ++ [role: "worker"]) end
    assert %{session: "c1"} = Sandbox.Session.input(o ++ [role: "manager"])
    assert %{} = Sandbox.Session.input(Keyword.put(o, :access, %{}))
    prev = Application.get_env(:polianka, :allow_sandbox_none)
    Polianka.Config.put_test(:allow_sandbox_none, true)

    try do
      assert %{} = Sandbox.Session.input(o)
    after
      if prev == nil,
        do: Polianka.Config.delete_test(:allow_sandbox_none),
        else: Polianka.Config.put_test(:allow_sandbox_none, prev)
    end
  end

  test "a session's own dev/sessions/<name> (topic folder and cwd) is writable even with write: false", %{b: b} do
    troot = Path.join(b.repo, "topic")
    File.mkdir_p!(troot)

    o = [
      id: "c2",
      run: b.run,
      cwd: b.repo,
      home: b.jhome,
      user_home: b.uh,
      access: %{"write" => false},
      role: "manager",
      name: "w7",
      topic_root: troot
    ]

    %{access: %{"write" => w}} = Sandbox.Session.input(o)

    assert Enum.sort(w) ==
             Enum.sort([Path.join([troot, "dev", "sessions", "w7"]), Path.join([b.repo, "dev", "sessions", "w7"])])

    assert Enum.all?(w, &File.dir?/1)
    # a name that could escape is ignored
    %{access: %{"write" => []}} = Sandbox.Session.input(Keyword.put(o, :name, "../x"))
  end
end
