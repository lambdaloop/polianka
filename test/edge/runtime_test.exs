defmodule Polianka.Edge.RuntimeTest do
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Prompts

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text), do: note({:send_message, id, text})
    def answer(id, text), do: (note({:answer, id, text}); Process.get(:answer_reply, {:error, :no_question}))
    def request(id, body), do: note({:request, id, body})
    def resume(id), do: note({:resume, id})
    def info(id), do: (note({:info, id}); %{status: :working})
    defp note(m), do: (send(:persistent_term.get({__MODULE__, :test}), {:fake, m}); :ok)
  end

  setup do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}], Process.whereis(name) == nil,
        do: start_supervised!(spec)
    root = Path.join(System.tmp_dir!(), "pe-runtime-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    me = self()
    :persistent_term.put({FakeSession, :test}, me)
    opts = [
      name: :"rt#{System.unique_integer([:positive])}", root: root, edge: "e1",
      start: fn o -> send(me, {:start, o}); {:ok, self()} end,
      stop: fn id -> send(me, {:stop, id}); :ok end,
      session: FakeSession,
      publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end
    ]
    {:ok, root: root, opts: opts}
  end

  defp start(c, extra \\ []) do
    opts = Keyword.merge(c.opts, extra)
    pid = start_supervised!({Runtime, opts}, id: opts[:name])
    {pid, opts[:name]}
  end

  defp spawn_cmd(sid, extra \\ %{}),
    do: Map.merge(%{"op" => "spawn", "session" => sid, "topic" => "t1", "role" => "worker", "name" => "w",
                    "spawn" => %{"task" => "do it", "done_when" => "done"}}, extra)

  test "spawn starts the session with role prompt, cwd and topic, then sends the task card", c do
    {_, rt} = start(c)
    assert %{"accepted" => true, "session" => "s1"} = Runtime.handle(rt, spawn_cmd("s1"))
    assert_receive {:start, o}
    assert o[:id] == "s1" and o[:topic] == "t1" and o[:role] == "worker"
    assert File.dir?(o[:cwd])
    assert o[:policy][:system_prompt_append] =~ "Role: worker"
    assert o[:policy][:writes] == [o[:cwd]]
    assert_receive {:fake, {:send_message, "s1", card}}
    assert card =~ "[polianka task] w" and card =~ "do it" and card =~ "Done when"
    assert_receive {:pub, "s1", "t1", %{"type" => "session.status", "node" => "s1", "payload" => %{"status" => "running"}}}
    assert %{"s1" => %{"status" => "live", "cwd" => _}} = Runtime.sessions(rt)
    # idempotent on the session id
    assert %{"dup" => true} = Runtime.handle(rt, spawn_cmd("s1"))
    refute_receive {:start, _}, 50
  end

  test "manager spawn gets no writes and no task card without a task", c do
    {_, rt} = start(c)
    Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
    assert_receive {:start, o}
    assert o[:policy][:writes] == [] and o[:policy][:system_prompt_append] =~ "manager"
    refute_receive {:fake, {:send_message, _, _}}, 100
  end

  test "workers take a worktree when a repo is set", c do
    me = self()
    {_, rt} = start(c, repo: "/repo", worktree: fn repo, dest, br -> send(me, {:wt, repo, dest, br}); {:ok, dest} end)
    Runtime.handle(rt, spawn_cmd("s2"))
    assert_receive {:wt, "/repo", dest, "pe/s2"}
    assert_receive {:start, o}
    assert o[:cwd] == dest
  end

  test "spawn failure is recorded and published", c do
    {_, rt} = start(c, start: fn _ -> {:error, :boom} end)
    Runtime.handle(rt, spawn_cmd("s3"))
    assert_receive {:pub, "s3", "t1", %{"type" => "session.status", "payload" => %{"status" => "errored"}}}
    assert %{"s3" => %{"status" => "failed"}} = Runtime.sessions(rt)
    assert %{"accepted" => false} = Runtime.handle(rt, %{"op" => "rpc", "session" => "s3", "rpc" => %{"type" => "prompt", "message" => "x"}})
  end

  test "rpc ops: prompt, follow_up, steer, abort, set_model, thinking", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}
    ok = fn cmd -> assert %{"accepted" => true} = Runtime.handle(rt, cmd) end

    ok.(%{"op" => "rpc", "session" => "s1", "rpc" => %{"type" => "prompt", "message" => "hi"}})
    assert_receive {:fake, {:send_message, "s1", "hi"}}
    ok.(%{"op" => "rpc", "node" => "s1", "args" => %{"rpc" => %{"type" => "follow_up", "message" => "later"}}})
    assert_receive {:fake, {:send_message, "s1", "later"}}
    ok.(%{"op" => "send", "session" => "s1", "type" => "steer", "message" => "turn left"})
    assert_receive {:fake, {:request, "s1", %{req: "soft_interrupt", content: "turn left"}}}
    ok.(%{"op" => "rpc", "node" => "s1", "args" => %{"rpc" => %{"type" => "abort"}}})
    assert_receive {:fake, {:request, "s1", %{req: "cancel"}}}
    ok.(%{"op" => "set_model", "node" => "s1", "args" => %{"type" => "set_model", "provider" => "p", "modelId" => "m", "level" => "high"}})
    assert_receive {:fake, {:request, "s1", %{req: "set_model", model: "p/m"}}}
    assert_receive {:fake, {:request, "s1", %{req: "set_reasoning_effort", effort: "high"}}}
    ok.(%{"op" => "rpc", "node" => "s1", "args" => %{"rpc" => %{"type" => "set_thinking_level", "level" => "low"}}})
    assert_receive {:fake, {:request, "s1", %{req: "set_reasoning_effort", effort: "low"}}}
    assert %{"accepted" => false, "error" => "unknown session" <> _} = Runtime.handle(rt, %{"op" => "rpc", "node" => "nope"})
  end

  test "answer_ask answers a pending question, else delivers the answer message", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}
    Runtime.handle(rt, %{"op" => "answer_ask", "node" => "s1", "args" => %{"ask" => "a1", "text" => "yes"}})
    assert_receive {:fake, {:answer, "s1", text}}
    assert text =~ "[polianka answer] a1" and text =~ ~s(Lili answered: "yes")
    assert_receive {:fake, {:send_message, "s1", ^text}}
    assert Prompts.answer_text(%{"ask" => "a2", "option" => "B"}) =~ "Lili chose B"
  end

  test "kill, complete and resume", c do
    {_, rt} = start(c)
    for s <- ~w(s1 s2), do: Runtime.handle(rt, spawn_cmd(s, %{"spawn" => nil}))
    assert_receive {:start, _}
    assert_receive {:start, _}
    _ = Runtime.sessions(rt)
    Process.sleep(20)

    assert %{"status" => "killed"} = Runtime.handle(rt, %{"op" => "kill", "node" => "s1"})
    assert_receive {:stop, "s1"}
    assert_receive {:pub, "s1", "t1", %{"type" => "session.stopped", "payload" => %{"reason" => "killed"}}}

    assert %{"status" => "completed"} = Runtime.handle(rt, %{"op" => "complete_session", "node" => "s2", "args" => %{"outcome" => "ok"}})
    assert_receive {:stop, "s2"}
    assert_receive {:pub, "s2", "t1", %{"type" => "session.completed", "payload" => %{"outcome" => "ok"}}}

    assert %{"accepted" => true} = Runtime.handle(rt, %{"op" => "resume", "node" => "s1"})
    assert_receive {:start, o}
    assert o[:id] == "s1"
    assert_receive {:pub, "s1", "t1", %{"type" => "session.resumed"}}
    assert %{"s1" => %{"status" => "live"}, "s2" => %{"status" => "completed"}} = Runtime.sessions(rt)
    assert %{"accepted" => false} = Runtime.handle(rt, %{"op" => "nope"})
  end

  test "core-driven kill/complete are quiet (core already recorded them)", c do
    {_, rt} = start(c)
    for s <- ~w(s1 s2), do: Runtime.handle(rt, spawn_cmd(s, %{"spawn" => nil}))
    assert_receive {:start, _}
    assert_receive {:start, _}
    Process.sleep(20)
    assert %{"status" => "killed"} = Runtime.handle(rt, %{"op" => "kill", "session" => "s1", "quiet" => true})
    assert_receive {:stop, "s1"}
    assert %{"status" => "completed"} = Runtime.handle(rt, %{"op" => "complete_session", "session" => "s2", "quiet" => true})
    assert_receive {:stop, "s2"}
    refute_receive {:pub, _, _, %{"type" => "session.stopped"}}, 100
    refute_received {:pub, _, _, %{"type" => "session.completed"}}
  end

  test "write_files writes relative files under an absolute root and refuses escapes", c do
    {_, rt} = start(c)
    dir = Path.join(c.root, "proj")
    assert %{"accepted" => true} =
             Runtime.handle(rt, %{"op" => "write_files", "root" => dir, "files" => [%{"path" => "dev/suggestions/pr_1.md", "text" => "# hi\n"}]})
    assert File.read!(Path.join(dir, "dev/suggestions/pr_1.md")) == "# hi\n"
    assert %{"accepted" => false} = Runtime.handle(rt, %{"op" => "write_files", "root" => dir, "files" => [%{"path" => "../x", "text" => "no"}]})
    refute File.exists?(Path.join(c.root, "x"))
    assert %{"accepted" => false} = Runtime.handle(rt, %{"op" => "write_files", "root" => "rel", "files" => []})
  end

  test "registry is durable and live sessions are reattached at boot", c do
    {pid, rt} = start(c, boot: false)
    for s <- ~w(s1 s2 s3), do: Runtime.handle(rt, spawn_cmd(s, %{"spawn" => nil}))
    for _ <- 1..3, do: assert_receive({:start, _})
    Process.sleep(20)
    Runtime.handle(rt, %{"op" => "kill", "node" => "s2"})
    assert_receive {:stop, "s2"}
    _ = pid
    stop_supervised!(rt)

    {_, rt2} = start(c, boot_opts: [every_ms: 1, batch: 1])
    assert_receive {:start, a}
    assert_receive {:start, b}
    refute_receive {:start, _}, 100
    assert Enum.sort([a[:id], b[:id]]) == ["s1", "s3"]
    assert is_binary(a[:cwd]) and a[:policy][:system_prompt_append] =~ "worker"
    assert map_size(Runtime.sessions(rt2)) == 3
  end

  test "handler returns an error map when the runtime is down" do
    assert %{"accepted" => false} = Runtime.handler(:no_such_runtime).(%{"op" => "spawn"})
  end

  test "prompts from a dir strip front matter", %{root: root} do
    File.mkdir_p!(Path.join(root, "build"))
    File.write!(Path.join([root, "build", "worker.md"]), "---\nid: w\n---\n# custom worker\n")
    assert Prompts.for_role("worker", prompts_dir: root) == "# custom worker"
    assert Prompts.for_role(:manager, prompts_dir: root) =~ "topic manager"
  end

  test "the daemon run dir stays short enough for the api socket" do
    long = Path.join(System.tmp_dir!(), String.duplicate("d", 90))
    run = Polianka.Edge.Runtime.default_run(%{o: [], root: long})
    assert byte_size(Path.join(run, "jcode-api.sock")) < 108
    assert Polianka.Edge.Runtime.default_run(%{o: [], root: "/tmp/e"}) == "/tmp/e/run"
  end

  test "topic actions read the adopted manager's topic folder, else the edge repo" do
    dir = System.tmp_dir!()
    st = %{o: [repo: "/edge/repo"]}
    assert Polianka.Edge.Runtime.host_repo(st, %{"adopted" => true, "cwd" => dir}) == dir
    assert Polianka.Edge.Runtime.host_repo(st, %{"cwd" => dir}) == "/edge/repo"
    assert Polianka.Edge.Runtime.host_repo(st, %{"adopted" => true, "cwd" => "/no/such/dir"}) == "/edge/repo"
  end

  test "a spawned child without a role gets its mode's default role" do
    alias Polianka.Edge.Runtime
    assert Runtime.child_role(%{"mode" => "build"}) == "builder"
    assert Runtime.child_role(%{"spawn" => %{"mode" => "ops"}}) == "operator"
    assert Runtime.child_role(%{"mode" => "studio"}) == "studio"
    assert Runtime.child_role(%{}) == "thread"
    assert "hub_watch" in Polianka.Tools.Defs.names_for("builder")
  end

  test "send now maps to the session's send_now, a plain abort to cancel" do
    assert Polianka.Edge.Runtime.rpc_requests(%{"type" => "abort", "send_now" => true}) == [:send_now]
    assert Polianka.Edge.Runtime.rpc_requests(%{"type" => "abort"}) == [{:request, %{req: "cancel"}}]
  end

end
