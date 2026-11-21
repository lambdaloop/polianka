defmodule Polianka.LocalTest do
  use ExUnit.Case, async: true

  alias Polianka.Local

  # A fake target: answers every hello for "s1" and records frames.
  defmodule Router do
    def route(%{"session_id" => "s1"} = hello, conn, test) do
      send(test, {:hello, hello, conn})
      {:ok, test, %{"t" => "welcome_child", "topic" => "t1", "gen" => 1}}
    end

    def route(_hello, _conn, _test), do: {:error, "unknown_session"}
  end

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "pl#{System.unique_integer([:positive])}")
    path = Path.join(dir, "e.sock")
    name = Module.concat(__MODULE__, "L#{ctx.line}")
    opts = [path: path, name: name, router: {Router, :route, [self()]}] ++ Map.get(ctx, :local_opts, [])
    start_supervised!({Local, opts})
    on_exit(fn -> File.rm_rf(dir) end)
    %{path: path, dir: dir}
  end

  defp connect(path) do
    {:ok, s} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false, buffer: 1_000_000])
    s
  end

  defp put(s, frame), do: :ok = :gen_tcp.send(s, JSON.encode!(frame) <> "\n")

  defp get(s, ms \\ 1_000) do
    case :gen_tcp.recv(s, 0, ms) do
      {:ok, line} -> JSON.decode!(line)
      e -> e
    end
  end

  defp hello(sid \\ "s1"), do: %{"t" => "hello_child", "session_id" => sid, "pid" => 1, "cwd" => "/"}

  test "socket is 0600 in a 0700 dir", %{path: path, dir: dir} do
    assert {:ok, %{mode: m}} = File.stat(path)
    assert Bitwise.band(m, 0o777) == 0o600
    assert {:ok, %{mode: d}} = File.stat(dir)
    assert Bitwise.band(d, 0o777) == 0o700
  end

  test "hello gets welcome, frames reach the target, target writes back", %{path: path} do
    s = connect(path)
    put(s, hello())
    assert %{"t" => "welcome_child", "topic" => "t1"} = get(s)
    assert_receive {:hello, %{"session_id" => "s1"}, conn}

    put(s, %{"t" => "host_event", "ev" => %{"type" => "agent_start"}})
    assert_receive {:local_frame, ^conn, %{"t" => "host_event", "ev" => %{"type" => "agent_start"}}}

    Local.Conn.send_frame(conn, %{"t" => "host_cmd", "req_id" => "h1", "cmd" => %{"type" => "get_state"}})
    assert %{"t" => "host_cmd", "req_id" => "h1"} = get(s)
  end

  test "ping answered by the connection itself", %{path: path} do
    s = connect(path)
    put(s, hello())
    _ = get(s)
    put(s, %{"t" => "ping"})
    assert %{"t" => "pong"} = get(s)
  end

  test "unknown session is refused and closed", %{path: path} do
    s = connect(path)
    put(s, hello("nope"))
    assert %{"t" => "error", "error" => "unknown_session"} = get(s)
    assert {:error, :closed} = get(s)
  end

  test "first frame must be hello", %{path: path} do
    s = connect(path)
    put(s, %{"t" => "host_event", "ev" => %{}})
    assert %{"t" => "error"} = get(s)
    assert {:error, :closed} = get(s)
  end

  test "bad json and invalid frames are reported, connection survives", %{path: path} do
    s = connect(path)
    put(s, hello())
    _ = get(s)
    :gen_tcp.send(s, "{not json\n")
    assert %{"t" => "error"} = get(s)
    put(s, %{"t" => "host_res", "ok" => true})
    assert %{"t" => "error"} = get(s)
    put(s, %{"t" => "ping"})
    assert %{"t" => "pong"} = get(s)
  end

  @tag local_opts: [hello_ms: 100]
  test "silent client is dropped after the hello deadline", %{path: path} do
    s = connect(path)
    assert {:error, :closed} = (fn -> _ = get(s, 2_000); get(s, 2_000) end).()
  end

  @tag local_opts: [max_line: 1_000]
  test "overlong line closes the connection", %{path: path} do
    s = connect(path)
    put(s, hello())
    _ = get(s)
    :gen_tcp.send(s, String.duplicate("x", 5_000) <> "\n")
    assert {:error, :closed} = (fn -> _ = get(s); get(s) end).()
  end

  test "a killed connection process closes the socket", %{path: path} do
    s = connect(path)
    put(s, hello())
    _ = get(s)
    assert_receive {:hello, _, conn}
    Process.exit(conn, :kill)
    assert {:error, :closed} = get(s)
  end
end
