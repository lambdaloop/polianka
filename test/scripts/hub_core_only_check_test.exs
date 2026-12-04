defmodule Polianka.Scripts.HubCoreOnlyCheckTest do
  # scripts/hub-core-only-check.sh against a fake release (python, no BEAM): it serves /health with the roles of
  # POLIANKA_ROLE and answers a /ws/topic hello like the hub (nack not_home, or welcome with
  # FAKE_REPLY=welcome) when the token is the scratch one.
  use ExUnit.Case, async: true

  @script Path.expand("scripts/hub-core-only-check.sh")

  @fake ~S"""
  #!/usr/bin/env python3
  import base64, hashlib, json, os, socketserver, struct, sys
  with open(os.environ["FAKE_LOG"], "a") as f:
      f.write(json.dumps({k: os.environ.get(k) for k in ["POLIANKA_ROLE", "POLIANKA_DATA", "POLIANKA_TOPIC_LINK",
          "RELEASE_DISTRIBUTION", "POLIANKA_REMOTE_EDGES", "HOME", "POLIANKA_TOPICS_DIR"]} | {"argv": sys.argv[1:], "cwd": os.getcwd()}) + "\n")
  roles = os.environ.get("FAKE_ROLES") or os.environ["POLIANKA_ROLE"]
  token = os.environ["POLIANKA_EXT_TOKENS"].split(":", 1)[1]

  class H(socketserver.StreamRequestHandler):
      def handle(self):
          head = b""
          while b"\r\n\r\n" not in head:
              c = self.request.recv(4096)
              if not c: return
              head += c
          line = head.split(b"\r\n")[0].decode()
          if line.startswith("GET /health"):
              body = json.dumps({"ok": True, "roles": roles.split(",")}).encode()
              self.request.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
              return
          key = [l.split(b":", 1)[1].strip() for l in head.split(b"\r\n") if l.lower().startswith(b"sec-websocket-key")][0]
          acc = base64.b64encode(hashlib.sha1(key + b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11").digest())
          self.request.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " + acc + b"\r\n\r\n")
          b0, b1 = self.rfile.read(2)
          n = b1 & 0x7F
          if n == 126: n = struct.unpack(">H", self.rfile.read(2))[0]
          m = self.rfile.read(4)
          hello = json.loads(bytes(b ^ m[i % 4] for i, b in enumerate(self.rfile.read(n))))
          if hello.get("token") == token and hello.get("mode") == "smoke":
              if os.environ.get("FAKE_REPLY") == "welcome":
                  p = json.dumps({"t": "welcome", "proto": 1, "topic": hello["topic"]}).encode()
              else:
                  p = json.dumps({"t": "nack", "reason": "not_home", "text": "this topic is served by the live node"}).encode()
              self.request.sendall(bytes([0x81, len(p)]) + p)
          else:
              p = struct.pack(">H", 4002) + b"auth"
              self.request.sendall(bytes([0x88, len(p)]) + p)

  socketserver.TCPServer.allow_reuse_address = True
  with socketserver.ThreadingTCPServer(("127.0.0.1", int(os.environ["POLIANKA_PORT"])), H) as srv:
      srv.serve_forever()
  """

  setup do
    base = Path.join(System.tmp_dir!(), "pe-cc-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    rel = Path.join(base, "polianka")
    File.write!(rel, @fake)
    File.chmod!(rel, 0o755)
    log = Path.join(base, "calls.log")
    on_exit(fn -> File.rm_rf(base) end)

    env = [
      {"POLIANKA_RELEASE", rel},
      {"FAKE_LOG", log},
      {"CHECK_BASE", base},
      {"CHECK_WAIT", "20"},
      # the live unit's values must not reach the scratch boot
      {"POLIANKA_REMOTE_EDGES", "1"},
      {"POLIANKA_DATA", "/live/data"},
      {"POLIANKA_ROLE", "core,edge"}
    ]

    {:ok, env: env, log: log, base: base}
  end

  defp run(env, over \\ []) do
    env = Enum.reduce(over, env, fn {k, _} = kv, acc -> List.keystore(acc, k, 0, kv) end)
    System.cmd("bash", [@script], env: env, stderr_to_stdout: true)
  end

  test "role core on scratch data: health and the topic link pass", %{env: env, log: log, base: base} do
    assert {out, 0} = run(env)
    assert out =~ ~s(ok   health: ok true, roles ["core"])
    assert out =~ "ok   ws/topic: smoke hello -> nack not_home"

    [boot] = log |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert %{"POLIANKA_ROLE" => "core", "POLIANKA_TOPIC_LINK" => "1", "RELEASE_DISTRIBUTION" => "none"} = boot
    assert boot["argv"] == ["start"]
    assert boot["POLIANKA_REMOTE_EDGES"] == nil
    scratch = boot["cwd"]
    assert String.starts_with?(scratch, base)
    assert boot["POLIANKA_DATA"] == Path.join(scratch, "data")
    assert boot["HOME"] == Path.join(scratch, "home")
    assert boot["POLIANKA_TOPICS_DIR"] == Path.join(scratch, "topics")
    # the scratch dir and the booted node are gone afterwards
    refute File.exists?(scratch)
  end

  test "a welcome passes the topic link check too", %{env: env} do
    assert {out, 0} = run(env, [{"FAKE_REPLY", "welcome"}])
    assert out =~ "ok   ws/topic: smoke hello -> welcome"
  end

  test "a node that still reports the edge role fails the check", %{env: env} do
    assert {out, 1} = run(env, [{"FAKE_ROLES", "core,edge"}])
    assert out =~ ~s(FAIL health: ok true, roles ["core","edge"])
    assert out =~ "ok   ws/topic"
  end

  test "a release that never answers fails within the wait", %{env: env, base: base} do
    dead = Path.join(base, "dead")
    File.write!(dead, "#!/usr/bin/env bash\nexit 3\n")
    File.chmod!(dead, 0o755)
    assert {out, 1} = run(env, [{"POLIANKA_RELEASE", dead}])
    assert out =~ "FAIL health: no answer"
  end

  test "the hub unit runs role core only" do
    unit = File.read!(Path.expand("rel/polianka-elixir.service"))
    assert ["Environment=POLIANKA_ROLE=core"] = Enum.filter(String.split(unit, "\n"), &(&1 =~ "POLIANKA_ROLE"))
  end

  test "no release is a usage error", %{env: env, base: base} do
    assert {out, 2} = run(env, [{"POLIANKA_RELEASE", Path.join(base, "missing")}])
    assert out =~ "no executable release"
  end
end
