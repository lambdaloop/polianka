defmodule Polianka.EgressTest do
  use ExUnit.Case, async: false
  alias Polianka.Egress
  alias Polianka.Egress.{Conn, Listener, Policy}

  @moduletag :egress

  setup do
    sup = :"egress_sup_#{System.unique_integer([:positive])}"
    start_supervised!({Polianka.Egress.Supervisor, name: sup})
    dir = Path.join(System.tmp_dir!(), "pe-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, sup: sup, dir: dir}
  end

  defp start_proxy(ctx, policy, extra \\ []) do
    me = self()

    {:ok, pid} =
      Egress.start_session(
        [
          run_dir: ctx.dir,
          supervisor: ctx.sup,
          session: "s1",
          policy: policy,
          on_event: fn ev -> send(me, {:event, ev}) end
        ] ++ extra
      )

    {pid, Egress.sock_path(ctx.dir)}
  end

  # TLS-less "host": echo server, or a tiny HTTP responder.
  defp server(kind) do
    {:ok, ls} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true, exit_on_close: false])
    {:ok, port} = :inet.port(ls)
    spawn_link(fn -> accept(ls, kind) end)
    port
  end

  defp accept(ls, kind) do
    {:ok, s} = :gen_tcp.accept(ls)
    pid = spawn(fn -> receive do: (:go -> serve(s, kind)) end)
    :gen_tcp.controlling_process(s, pid)
    send(pid, :go)
    accept(ls, kind)
  end

  defp serve(s, :echo) do
    case :gen_tcp.recv(s, 0) do
      {:ok, d} ->
        :gen_tcp.send(s, d)
        serve(s, :echo)

      _ ->
        :ok
    end
  end

  defp serve(s, :http) do
    {:ok, _} = :gen_tcp.recv(s, 0)
    :gen_tcp.send(s, "HTTP/1.1 200 OK\r\nContent-Length: 13\r\nConnection: close\r\n\r\nhello-egress\n")
    :gen_tcp.close(s)
  end

  # reads until the peer shuts down its writing side, then answers (a client that half-closes)
  defp serve(s, :eof_reply) do
    case :gen_tcp.recv(s, 0) do
      {:ok, _} ->
        serve(s, :eof_reply)

      {:error, :closed} ->
        :gen_tcp.send(s, "bye")
        :gen_tcp.close(s)
    end
  end

  defp proxy_req(sock, req) do
    {:ok, c} = :gen_tcp.connect({:local, String.to_charlist(sock)}, 0, [:binary, active: false])
    :ok = :gen_tcp.send(c, req)
    {:ok, resp} = :gen_tcp.recv(c, 0, 5000)
    {c, resp}
  end

  test "policy matching: exact, *.suffix, ports" do
    p = Policy.new(%{allow: ["*.example.org", "db.local:5432"], defaults: true})
    assert Policy.decide(p, "api.anthropic.com", 443) == :allow
    assert Policy.decide(p, "API.Anthropic.com", 80) == :allow
    assert Policy.decide(p, "api.anthropic.com", 22) == :deny
    assert Policy.decide(p, "a.b.example.org", 443) == :allow
    assert Policy.decide(p, "example.org", 443) == :deny
    assert Policy.decide(p, "evilexample.org", 443) == :deny
    assert Policy.decide(p, "db.local", 5432) == :allow
    assert Policy.decide(p, "db.local", 443) == :deny
    assert Policy.decide(p, "evil.com", 443) == :deny
    assert Policy.decide(Policy.new(%{mode: :allow_all}), "evil.com", 443) == :public_only
    assert Policy.private_ip?({127, 0, 0, 1}) and Policy.private_ip?({10, 1, 2, 3})
    refute Policy.private_ip?({1, 1, 1, 1})
  end

  test "request parsing limits" do
    assert {:ok, "CONNECT", "a.com", 443, nil} = Conn.parse_request("CONNECT a.com:443 HTTP/1.1\r\n")
    assert {:ok, "GET", "a.com", 80, "/x?y"} = Conn.parse_request("GET http://a.com/x?y HTTP/1.1\r\n")
    assert {:ok, "CONNECT", "::1", 443, nil} = Conn.parse_request("CONNECT [::1]:443 HTTP/1.1\r\n")
    assert {:bad, _} = Conn.parse_request("CONNECT a.com HTTP/1.1\r\n")
    assert {:bad, _} = Conn.parse_request("GET /rel HTTP/1.1\r\n")
    assert {:bad, _} = Conn.parse_request("CONNECT a.com:99999 HTTP/1.1\r\n")
  end

  test "allowlisted CONNECT relays bytes", ctx do
    port = server(:echo)
    {_pid, sock} = start_proxy(ctx, %{allow: ["127.0.0.1:#{port}"]})
    {c, resp} = proxy_req(sock, "CONNECT 127.0.0.1:#{port} HTTP/1.1\r\nHost: x\r\n\r\n")
    assert resp =~ "HTTP/1.1 200"
    :gen_tcp.send(c, "ping")
    assert {:ok, "ping"} = :gen_tcp.recv(c, 0, 2000)
  end

  test "a client half-close still gets the upstream answer", ctx do
    port = server(:eof_reply)
    {_pid, sock} = start_proxy(ctx, %{allow: ["127.0.0.1:#{port}"]})
    {c, resp} = proxy_req(sock, "CONNECT 127.0.0.1:#{port} HTTP/1.1\r\nHost: x\r\n\r\n")
    assert resp =~ "HTTP/1.1 200"
    :ok = :gen_tcp.send(c, "request")
    :ok = :gen_tcp.shutdown(c, :write)
    assert {:ok, "bye"} = :gen_tcp.recv(c, 0, 3000)
  end

  test "plain absolute-URI HTTP is forwarded in origin form", ctx do
    port = server(:http)
    {_pid, sock} = start_proxy(ctx, %{allow: ["127.0.0.1:#{port}"]})
    {_c, resp} = proxy_req(sock, "GET http://127.0.0.1:#{port}/a HTTP/1.1\r\nHost: x\r\nProxy-Authorization: z\r\n\r\n")
    assert resp =~ "hello-egress"
  end

  test "non-listed host gets 403 and a deny event", ctx do
    port = server(:echo)
    {_pid, sock} = start_proxy(ctx, %{})
    {_c, resp} = proxy_req(sock, "CONNECT 127.0.0.1:#{port} HTTP/1.1\r\n\r\n")
    assert resp =~ "HTTP/1.1 403"
    assert_receive {:event, %{type: :egress_denied, host: "127.0.0.1", port: ^port, session: "s1", at: %DateTime{}}}
  end

  defp connect_ok?(sock, host, port) do
    {c, r} = proxy_req(sock, "CONNECT #{host}:#{port} HTTP/1.1\r\n\r\n")
    :gen_tcp.close(c)
    r =~ "HTTP/1.1 200"
  end

  test "defaults include model hosts and read-only package hosts" do
    p = Policy.new(%{})

    for h <- ~w(api.anthropic.com pypi.org files.pythonhosted.org registry.npmjs.org conda.anaconda.org
                x.prefix.dev crates.io codeload.github.com huggingface.co cas.hf.co cdn-lfs.huggingface.co),
        do: assert(Policy.decide(p, h, 443) == :allow, h)

    assert Policy.decide(p, "upload.pypi.org", 443) == :deny
    assert Policy.decide(Policy.new(%{defaults: false}), "pypi.org", 443) == :deny
  end

  # runtime grants go straight to the session's listener (production passes standing grants as policy.grants)
  defp grant(pid, g) when is_pid(pid), do: Listener.grant(pid, g)

  defp grant(session, g) do
    case Registry.lookup(Polianka.Egress.Registry, session) do
      [{pid, _} | _] -> grant(pid, g)
      [] -> {:error, :no_session}
    end
  end

  test "grant :once allows exactly one connection", ctx do
    port = server(:echo)
    {_pid, sock} = start_proxy(ctx, %{})
    assert {:ok, "g1"} = grant("s1", %{id: "g1", host: "127.0.0.1", port: port, scope: :once})
    assert connect_ok?(sock, "127.0.0.1", port)
    assert_receive {:event, %{type: :egress_allowed, reason: {:granted, "g1"}}}
    refute connect_ok?(sock, "127.0.0.1", port)
    assert Egress.grants("s1") == []
  end

  test "grant ttl expiry and revoke", ctx do
    port = server(:echo)
    {pid, sock} = start_proxy(ctx, %{})
    {:ok, _} = grant(pid, %{id: "t", host: "127.0.0.1", port: port, scope: :topic, ttl_ms: 100})
    assert connect_ok?(sock, "127.0.0.1", port)
    Polianka.TestWait.until(fn -> not connect_ok?(sock, "127.0.0.1", port) end)
    refute connect_ok?(sock, "127.0.0.1", port)
    assert Egress.grants(pid) == []
    {:ok, _} = grant(pid, %{id: "r", host: "127.0.0.1", port: port, scope: :topic})
    :ok = Egress.revoke("s1", "r")
    refute connect_ok?(sock, "127.0.0.1", port)
    assert grant("nope", %{host: "x"}) == {:error, :no_session}
  end

  test "topic grant is reused, standing grants from policy", ctx do
    port = server(:echo)
    {_pid, sock} = start_proxy(ctx, %{grants: [%{id: "st", host: "127.0.0.1", port: port}]})
    for _ <- 1..3, do: assert(connect_ok?(sock, "127.0.0.1", port))
    assert [%{id: "st", scope: :topic, left: :infinity}] = Egress.grants("s1")
  end

  test "deny events rate limited per host; 403 body tells how to ask", ctx do
    {_pid, sock} = start_proxy(ctx, %{}, deny_window: 300)
    {_c, r} = proxy_req(sock, "CONNECT 127.0.0.9:443 HTTP/1.1\r\n\r\n")
    assert r =~ "403"

    assert r =~
             ~s|polianka: 127.0.0.9 is not allowed for this session. If you need it, ask Lili with hub_access_request {add:{network:"on"}, why:"<one line on why the task needs 127.0.0.9>"}.|

    assert_receive {:event, %{type: :egress_denied, host: "127.0.0.9"}}
    for _ <- 1..3, do: proxy_req(sock, "CONNECT 127.0.0.9:443 HTTP/1.1\r\n\r\n")
    proxy_req(sock, "CONNECT 127.0.0.8:443 HTTP/1.1\r\n\r\n")
    assert_receive {:event, %{type: :egress_denied, host: "127.0.0.8"}}
    refute_received {:event, %{host: "127.0.0.9"}}
    Process.sleep(350)
    proxy_req(sock, "CONNECT 127.0.0.9:443 HTTP/1.1\r\n\r\n")
    assert_receive {:event, %{type: :egress_denied, host: "127.0.0.9"}}
  end

  test "allowlist refuses names resolving to private addresses unless allow_private", ctx do
    port = server(:echo)
    {pid, sock} = start_proxy(ctx, %{allow: ["localhost:#{port}"]})
    {_c, r} = proxy_req(sock, "CONNECT localhost:#{port} HTTP/1.1\r\n\r\n")
    assert r =~ "403"
    assert_receive {:event, %{type: :egress_denied, reason: :private_address}}
    # grants are checked the same way
    {:ok, _} = grant(pid, %{host: "localhost", port: port, scope: :topic})
    refute connect_ok?(sock, "localhost", port)
    Egress.stop_session(pid, ctx.sup)
    {_pid, sock} = start_proxy(ctx, %{allow: ["localhost:#{port}"], allow_private: true})
    assert connect_ok?(sock, "localhost", port)
  end

  test "allow_all denies private targets and logs allowed ones", ctx do
    port = server(:echo)
    {_pid, sock} = start_proxy(ctx, %{mode: :allow_all})
    {_c, resp} = proxy_req(sock, "CONNECT 127.0.0.1:443 HTTP/1.1\r\n\r\n")
    assert resp =~ "403"
    assert_receive {:event, %{type: :egress_denied, reason: :private_address}}
    {_c, resp} = proxy_req(sock, "CONNECT 127.0.0.1:#{port} HTTP/1.1\r\n\r\n")
    assert resp =~ "403"
  end

  test "allow_all refuses a granted name that resolves to a private address", ctx do
    port = server(:echo)
    {pid, sock} = start_proxy(ctx, %{mode: :allow_all})
    {:ok, _} = grant(pid, %{host: "localhost", port: port, scope: :topic})
    refute connect_ok?(sock, "localhost", port)
    assert_receive {:event, %{type: :egress_denied, reason: :private_address}}
  end

  test "a grant for host:port keeps that port unless :port is given" do
    assert %{port: 8080, entry: {:exact, "db.example.org", [8080]}} =
             Listener.normalize_grant(%{host: "db.example.org:8080"})

    assert %{port: 443} = Listener.normalize_grant(%{host: "db.example.org"})
    assert %{port: 9000} = Listener.normalize_grant(%{host: "db.example.org:8080", port: 9000})
  end

  test "oversized header line is rejected", ctx do
    {_pid, sock} = start_proxy(ctx, %{})
    {_c, resp} = proxy_req(sock, "CONNECT " <> String.duplicate("a", 20_000) <> ":443 HTTP/1.1\r\n\r\n")
    assert resp =~ "400"
  end

  test "connections are bounded", ctx do
    port = server(:echo)
    {pid, sock} = start_proxy(ctx, %{allow: ["127.0.0.1:#{port}"]}, max_conns: 2)

    for _ <- 1..2 do
      {_c, r} = proxy_req(sock, "CONNECT 127.0.0.1:#{port} HTTP/1.1\r\n\r\n")
      assert r =~ "200"
    end

    assert Listener.count(pid) == 2
    {_c, r} = proxy_req(sock, "CONNECT 127.0.0.1:#{port} HTTP/1.1\r\n\r\n")
    assert r =~ "503"
  end

  test "idle timeout closes relay", ctx do
    port = server(:echo)
    {_pid, sock} = start_proxy(ctx, %{allow: ["127.0.0.1:#{port}"]}, idle_timeout: 200)
    {c, _} = proxy_req(sock, "CONNECT 127.0.0.1:#{port} HTTP/1.1\r\n\r\n")
    assert {:error, :closed} = :gen_tcp.recv(c, 0, 2000)
  end

  test "sandbox_args modes" do
    assert {["--share-net"], [], nil} = Egress.sandbox_args(%{mode: :host_net}, "/x")
    {args, env, prelude} = Egress.sandbox_args(%{}, "/r/egress.sock")
    assert args == ["--unshare-net", "--bind", "/r/egress.sock", "/r/egress.sock"]
    assert {"HTTPS_PROXY", "http://127.0.0.1:18080"} in env
    assert {"no_proxy", "localhost,127.0.0.1,::1"} in env
    assert prelude =~ "UNIX-CONNECT:/r/egress.sock"
  end

  # --- real kernel sandbox ---------------------------------------------------

  defp bwrap(sock, env_override, cmd, opts \\ [stderr_to_stdout: true]) do
    {args, env, prelude} = Egress.sandbox_args(%{}, sock)
    env = Enum.reject(env, fn {k, _} -> Map.has_key?(env_override, k) end) ++ Map.to_list(env_override)
    setenv = Enum.flat_map(env, fn {k, v} -> ["--setenv", k, v] end)

    argv =
      ~w(--ro-bind / / --dev /dev --proc /proc --unshare-user --unshare-pid --die-with-parent) ++
        args ++ setenv ++ ["--", "sh", "-c", prelude, "polianka-egress"] ++ cmd

    System.cmd("bwrap", argv, opts)
  end

  @curl ~w(curl -sS --max-time 5)

  @tag :bwrap
  test "curl in bwrap --unshare-net: allowed host via proxy, others refused, no direct net", ctx do
    port = server(:http)
    {_pid, sock} = start_proxy(ctx, %{allow: ["127.0.0.1:#{port}"]})
    # NO_PROXY normally exempts 127.0.0.1; clear it so the test "host" goes through the proxy.
    np = %{"NO_PROXY" => "", "no_proxy" => ""}

    # stdout and exit code only: pixi's libcurl can print a "no version information" warning on stderr
    assert {"hello-egress\n", 0} = bwrap(sock, np, @curl ++ ["http://127.0.0.1:#{port}/"], [])
    {out, code} = bwrap(sock, np, @curl ++ ["-f", "http://127.0.0.2:#{port}/"])
    assert code != 0 and out =~ "403"
    {out, code} = bwrap(sock, np, @curl ++ ["https://example.com/"])
    assert code != 0 and out =~ "403"
    assert_receive {:event, %{type: :egress_denied, host: "example.com", port: 443}}

    # Proxy bypassed: empty netns, no route, no DNS, host loopback unreachable.
    {_, code} = bwrap(sock, np, @curl ++ ["--noproxy", "*", "http://1.1.1.1/"])
    assert code != 0
    {_, code} = bwrap(sock, np, @curl ++ ["--noproxy", "*", "http://127.0.0.1:#{port}/"])
    assert code == 7
    {_, code} = bwrap(sock, np, @curl ++ ["--noproxy", "*", "https://example.com/"])
    assert code == 6
  end

  @jcode "/groups/karashchuk/home/karashchukl/projects/pi/jcode"
  test "jcode's reqwest honours proxy env (system-proxy feature, no global no_proxy)" do
    cargo = Path.join(@jcode, "Cargo.toml")

    if File.exists?(cargo) do
      [line] = cargo |> File.read!() |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, "reqwest ="))
      assert line =~ "system-proxy"
      # provider runtimes build clients without .no_proxy() outside tests
      for f <- Path.wildcard(Path.join(@jcode, "crates/jcode-provider-{anthropic,openai}*/src/**/*.rs")),
          not String.contains?(f, "test"),
          not String.ends_with?(f, "usage_recording.rs") do
        refute File.read!(f) =~ ".no_proxy()", f
      end
    end
  end
end
