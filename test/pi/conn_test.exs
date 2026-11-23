defmodule Polianka.Pi.ConnTest do
  use ExUnit.Case, async: true

  alias Polianka.Pi
  alias Polianka.Pi.Conn

  @adapter Path.expand("../../pi-adapter/host.mjs", __DIR__)

  setup ctx do
    n = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "pp#{n}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "e.sock")
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :sessions)
    start_supervised!({Polianka.Local, path: path, name: Module.concat(__MODULE__, "L#{n}"), router: {Pi, :route_hello, []}})
    on_exit(fn -> File.rm_rf(dir) end)
    id = "pi_t#{n}"
    _ = ctx
    %{path: path, dir: dir, sup: sup, id: id}
  end

  defp start(c, opts \\ []) do
    {:ok, id} = Pi.start_topic([id: c.id, topic: "topic1", home: c.dir, sup: c.sup, tools: []] ++ opts)
    id
  end

  defp connect(path, sid, extra \\ %{}) do
    {:ok, s} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false, buffer: 1_000_000])
    put(s, Map.merge(%{"t" => "hello_child", "session_id" => sid, "pid" => 4242, "cwd" => "/"}, extra))
    {s, get(s)}
  end

  defp put(s, f), do: :ok = :gen_tcp.send(s, JSON.encode!(f) <> "\n")

  defp get(s, ms \\ 2_000) do
    case :gen_tcp.recv(s, 0, ms) do
      {:ok, l} -> JSON.decode!(l)
      e -> e
    end
  end

  test "hello for an unknown session is refused", c do
    {_s, w} = connect(c.path, "nobody")
    assert w == %{"t" => "error", "error" => "unknown_session"}
  end

  test "welcome, command round trip, events fan out", c do
    id = start(c)
    :ok = Conn.subscribe(id)
    {s, w} = connect(c.path, id)
    assert %{"t" => "welcome_child", "topic" => "topic1", "session_id" => ^id, "resume" => false} = w
    assert_receive {:pi_event, ^id, %{"type" => "adapter_attached"}}

    task = Task.async(fn -> Conn.send_message(id, "hi") end)
    assert %{"t" => "host_cmd", "req_id" => rid, "cmd" => %{"type" => "prompt", "message" => "hi"}} = get(s)
    put(s, %{"t" => "host_res", "req_id" => rid, "ok" => true, "data" => %{"disposition" => "handled"}})
    assert {:ok, %{"disposition" => "handled"}} = Task.await(task)

    put(s, %{"t" => "host_event", "ev" => %{"type" => "agent_start"}})
    put(s, %{"t" => "host_event", "ev" => %{"type" => "turn_end"}})
    put(s, %{"t" => "host_event", "ev" => %{"type" => "agent_settled"}})
    assert_receive {:pi_event, ^id, %{"type" => "agent_start"}}
    assert_receive {:pi_event, ^id, %{"type" => "agent_settled"}}
    assert %{turns: 1, status: :idle, attached: true} = Conn.info(id)
  end

  test "host_res error comes back as {:error, _}", c do
    id = start(c)
    {s, _} = connect(c.path, id)
    task = Task.async(fn -> Conn.command(id, %{"type" => "bogus"}) end)
    assert %{"req_id" => rid} = get(s)
    put(s, %{"t" => "host_res", "req_id" => rid, "ok" => false, "error" => "unknown command: bogus"})
    assert {:error, "unknown command: bogus"} = Task.await(task)
  end

  test "commands while detached queue and replay after the next hello", c do
    id = start(c)
    assert {:ok, %{"disposition" => "queued"}} = Conn.send_message(id, "later")
    assert %{attached: false, queued: 1} = Conn.info(id)
    {s, _} = connect(c.path, id)
    assert %{"t" => "host_cmd", "cmd" => %{"type" => "prompt", "message" => "later"}} = get(s)
  end

  test "B1: a queued prompt survives a detach before host_res and a Pi.Conn restart", c do
    id = start(c)
    assert {:ok, %{"disposition" => "queued", "msg_id" => mid}} = Conn.send_message(id, "keep me")
    # persisted before any adapter shows up
    assert %{"queue" => [%{"msg_id" => ^mid}]} = JSON.decode!(File.read!(Path.join(c.dir, "pi_state.json")))

    {s, _} = connect(c.path, id)
    assert %{"t" => "host_cmd", "cmd" => %{"message" => "keep me", "msg_id" => ^mid}} = get(s)
    # adapter dies before acking: the message must not be lost
    :gen_tcp.close(s)
    Process.sleep(50)
    assert %{queued: 1, attached: false} = Conn.info(id)

    # and it survives a Pi.Conn restart
    :ok = DynamicSupervisor.terminate_child(c.sup, Conn.whereis(id))
    id = start(c)
    assert %{queued: 1} = Conn.info(id)

    {s2, _} = connect(c.path, id)
    assert %{"t" => "host_cmd", "req_id" => rid, "cmd" => %{"msg_id" => ^mid}} = get(s2)
    put(s2, %{"t" => "host_res", "req_id" => rid, "ok" => true, "data" => %{"disposition" => "handled"}})
    Process.sleep(50)
    assert %{queued: 0} = Conn.info(id)
    assert %{"queue" => []} = JSON.decode!(File.read!(Path.join(c.dir, "pi_state.json")))
  end

  test "B2: a launch that cannot start never crashes Pi.Conn and ends errored", c do
    launch = %{cmd: Path.join(c.dir, "no-such-binary"), args: [], sock: c.path}
    id = start(c, launch: launch, relaunch_backoff_ms: 5)
    pid = Conn.whereis(id)
    ref = Process.monitor(pid)
    info =
      Enum.reduce_while(1..100, nil, fn _, _ ->
        case Conn.info(id) do
          %{status: :errored} = i -> {:halt, i}
          i -> Process.sleep(50) && {:cont, i}
        end
      end)

    refute_received {:DOWN, ^ref, _, _, _}
    assert %{status: :errored, launches: 4} = info
    assert Conn.whereis(id) == pid
  end

  test "adapter disconnect detaches, reconnect resumes with the saved session file", c do
    id = start(c)
    :ok = Conn.subscribe(id)
    {s, _} = connect(c.path, id)
    put(s, %{"t" => "host_event", "ev" => %{"type" => "host_ready", "session_file" => "/x/s.jsonl"}})
    assert_receive {:pi_event, ^id, %{"type" => "host_ready"}}, 5_000
    :gen_tcp.close(s)
    assert_receive {:pi_event, ^id, %{"type" => "adapter_detached"}}, 5_000
    {_s2, w} = connect(c.path, id)
    assert %{"resume" => true, "session_file" => "/x/s.jsonl"} = w
  end

  test "a new hello replaces the old adapter connection", c do
    id = start(c)
    {s1, _} = connect(c.path, id)
    {s2, _} = connect(c.path, id)
    assert {:error, :closed} = (fn -> case get(s1, 1_000) do %{"t" => "error"} -> get(s1, 1_000); x -> x end end).()
    task = Task.async(fn -> Conn.command(id, %{"type" => "get_state"}) end)
    assert %{"t" => "host_cmd"} = get(s2)
    Task.shutdown(task, :brutal_kill)
  end

  test "tool_req and decide run off the session process", c do
    gate = self()

    tool_fun = fn tool, args, f ->
      send(gate, {:tool, tool, args})
      %{"t" => "tool_res", "req_id" => f["req_id"], "ok" => true, "text" => "done"}
    end

    id = start(c, tool_fun: tool_fun, decide_fun: fn "tool_call", _ -> %{"block" => false} end)
    {s, _} = connect(c.path, id)
    put(s, %{"t" => "tool_req", "req_id" => "q1", "tool" => "t_echo", "args" => %{"x" => 1}})
    assert %{"t" => "tool_res", "req_id" => "q1", "ok" => true, "text" => "done"} = get(s)
    assert_receive {:tool, "t_echo", %{"x" => 1}}
    put(s, %{"t" => "decide", "req_id" => "d1", "hook" => "tool_call", "payload" => %{}})
    assert %{"t" => "decided", "req_id" => "d1", "decision" => %{"block" => false}} = get(s)
  end

  test "a hung tool does not block commands", c do
    id = start(c, tool_fun: fn _, _, _ -> Process.sleep(:infinity) end)
    {s, _} = connect(c.path, id)
    put(s, %{"t" => "tool_req", "req_id" => "q1", "tool" => "slow", "args" => %{}})
    Process.sleep(50)
    assert %{attached: true} = Conn.info(id)
  end

  test "state survives a Pi.Conn restart via home", c do
    id = start(c)
    {s, _} = connect(c.path, id)
    put(s, %{"t" => "host_event", "ev" => %{"type" => "host_ready", "session_file" => "/y/z.jsonl"}})
    Process.sleep(50)
    :gen_tcp.close(s)
    :ok = DynamicSupervisor.terminate_child(c.sup, Conn.whereis(id))
    id = start(c)
    assert %{session_file: "/y/z.jsonl"} = Conn.info(id)
  end

  @tag :node
  test "real Node host with the fake pi backend: prompt, turn, restart, resume", c do
    node = System.find_executable("node") || flunk("node not on PATH")
    id = start(c)
    :ok = Conn.subscribe(id)
    args = [@adapter, "--backend", "fake", "--session-dir", c.dir]
    {:ok, a1} = Pi.Adapter.start(cmd: node, args: args ++ ["--session-id", id, "--sock", c.path], log: Path.join(c.dir, "a.log"))
    assert_receive {:pi_event, ^id, %{"type" => "host_ready", "session_file" => file}}, 5_000

    assert {:ok, %{"disposition" => "handled"}} = Conn.send_message(id, "hello")
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: hello"}}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "agent_settled"}}, 5_000

    ref = Process.monitor(a1)
    Pi.Adapter.stop(a1)
    assert_receive {:DOWN, ^ref, _, _, _}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "adapter_detached"}}, 5_000

    {:ok, a2} = Pi.Adapter.start(cmd: node, args: args ++ ["--session-id", id, "--sock", c.path], log: Path.join(c.dir, "a.log"))
    assert_receive {:pi_event, ^id, %{"type" => "adapter_attached", "resume" => true}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "host_ready", "session_file" => ^file, "entries" => 2}}, 5_000
    assert {:ok, %{"total" => 2}} = Conn.command(id, %{"type" => "get_entries"})
    Pi.Adapter.stop(a2)
  end

  test "start_topic wires a hub_* tool ctx by default", c do
    id = start(c)
    st = :sys.get_state(Conn.whereis(id))
    refute inspect(st, limit: :infinity) =~ "no_tool_ctx"
  end

  test "start_topic keeps an explicit :tool_fun", c do
    id = start(c, tool_fun: {Conn, :no_tool_ctx, []})
    assert inspect(:sys.get_state(Conn.whereis(id)), limit: :infinity) =~ "no_tool_ctx"
  end

  # accholes 6 (S1): a session with a token refuses hellos that lack it or carry another one
  test "hello must carry the session token", c do
    id = start(c, token: "sekret-token")
    {_s, w} = connect(c.path, id)
    assert w == %{"t" => "error", "error" => "bad_token"}
    {_s, w} = connect(c.path, id, %{"token" => "sekret-tokeX"})
    assert w == %{"t" => "error", "error" => "bad_token"}
    {_s, w} = connect(c.path, id, %{"token" => "sekret-token"})
    assert w["t"] == "welcome_child"
  end

end
