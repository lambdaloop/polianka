defmodule Polianka.Edge.RuntimeTest do
  use ExUnit.Case, async: false
  alias Polianka.Commands.Queue
  alias Polianka.Edge.Router
  alias Polianka.Edge.SessionTable

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.HostDeps
  alias Polianka.Edge.Runtime.Notes
  alias Polianka.Edge.Runtime.Ops
  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.Edge.Tick
  alias Polianka.Edge.TopicEdge

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text), do: note({:send_message, id, text})

    def answer(id, text),
      do:
        (
          note({:answer, id, text})
          Process.get(:answer_reply, {:error, :no_question})
        )

    def answer(id, text, ref),
      do:
        (
          note({:answer, id, text, ref})
          {:error, :no_question}
        )

    def request(id, body), do: note({:request, id, body})
    def resume(id), do: note({:resume, id})
    def note_human(id, text), do: note({:note_human, id, text})

    def info(id) do
      note({:info, id})

      case :persistent_term.get({__MODULE__, :status, id}, :persistent_term.get({__MODULE__, :status}, :working)) do
        :slow -> exit({:timeout, {GenServer, :call, [id, :info, 5000]}})
        st -> %{status: st, background: :persistent_term.get({__MODULE__, :bg}, [])}
      end
    end

    defp note(m),
      do:
        (
          send(:persistent_term.get({__MODULE__, :test}), {:fake, m})
          :ok
        )
  end

  defmodule IdSession do
    @moduledoc false
    # FakeSession that also reports the options of send_message/3 (cmd_id)
    defdelegate info(id), to: FakeSession
    def send_message(id, text), do: FakeSession.send_message(id, text)

    def send_message(id, text, opts),
      do: send(:persistent_term.get({FakeSession, :test}), {:fake3, id, text, opts}) && :ok

    def note_human(id, text), do: FakeSession.note_human(id, text)
    def request(id, body), do: FakeSession.request(id, body)
    def steer(id, text, opts), do: send(:persistent_term.get({FakeSession, :test}), {:fake3, id, text, opts}) && :ok
  end

  defmodule GoneSession do
    @moduledoc false
    # a session process that died: every call exits
    def answer(id, _), do: exit({:noproc, {GenServer, :call, [id]}})
    def send_message(id, _), do: exit({:noproc, {GenServer, :call, [id]}})
    def note_human(_, _), do: :ok
    def info(_), do: %{status: :idle}
  end

  defmodule SharedSession do
    @moduledoc false
    # a child still running inside the manager's daemon (started before children got their own home)
    def send_message(id, text) do
      send(:persistent_term.get({FakeSession, :test}), {:fake, {:send_message, id, text}})
      :ok
    end

    def info(id), do: info(id, 250)
    # ids listed under {__MODULE__, :slow} answer like a booting session: no reply within t, then a timeout exit
    def info(id, t) do
      if id in :persistent_term.get({__MODULE__, :slow}, []) do
        Process.sleep(t)
        exit({:timeout, {:gen_statem, :call, [id, :info]}})
      else
        %{status: :idle, run: :persistent_term.get({__MODULE__, :runs}, %{})[id]}
      end
    end
  end

  defmodule CallSession do
    @moduledoc false
    # a session that answers requests (Session.Server.call/3): replies from a scripted fun
    def send_message(id, text) do
      send(:persistent_term.get({FakeSession, :test}), {:fake, {:send_message, id, text}})
      :ok
    end

    def request(id, body), do: call(id, body, 0)

    def note_relaunch(id, why),
      do:
        (
          send(:persistent_term.get({FakeSession, :test}), {:fake, {:note_relaunch, id, why}})
          :ok
        )

    def info(_), do: %{status: :idle}

    def call(id, body, _t) do
      send(:persistent_term.get({FakeSession, :test}), {:call, id, body})
      :persistent_term.get({__MODULE__, :reply}).(body)
    end
  end

  defmodule BusySession do
    @moduledoc false
    # a live session mid-tool (always :working)
    def send_message(id, text) do
      send(:persistent_term.get({FakeSession, :test}), {:fake, {:send_message, id, text}})
      :ok
    end

    def request(id, body), do: CallSession.request(id, body)
    def call(id, body, t), do: CallSession.call(id, body, t)
    def info(_), do: %{status: :working}
  end

  setup do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    root = Path.join(System.tmp_dir!(), "pe-runtime-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    me = self()
    :persistent_term.put({FakeSession, :test}, me)
    # earlier tests leave fakes behind in persistent_term: clear them so each test sets its own
    for k <- [{CallSession, :reply}, {CallSession, :routes}, {SharedSession, :slow}, {SharedSession, :runs}],
        do: :persistent_term.erase(k)

    # never read Lili's real ~/.jcode/config.toml from tests
    Application.put_env(:polianka, :user_jcode_home, "/nonexistent/pe-test-jcode-home")

    opts = [
      name: :"rt#{System.unique_integer([:positive])}",
      root: root,
      edge: "e1",
      start: fn o ->
        send(me, {:start, o})
        {:ok, self()}
      end,
      stop: fn id ->
        send(me, {:stop, id})
        :ok
      end,
      # a failed launch is retried in production (4 attempts); tests that expect one failure ask for it
      launch_attempts: 1,
      session: FakeSession,
      publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end
    ]

    {:ok, root: root, opts: opts}
  end

  # `legacy:` rows are sessions an older edge left in the registry with their own home/run layout
  # (what the retired TS hand-over wrote): they are in runtime.db before the runtime boots.
  defp start(c, extra \\ []) do
    {legacy, extra} = Keyword.pop(extra, :legacy, [])
    {topics, extra} = Keyword.pop(extra, :topics, ["t1", "t2", "t", "ta", "tb"])
    opts = Keyword.merge(c.opts, extra)
    if legacy != [], do: seed_legacy(opts[:root], legacy)
    pid = start_supervised!({Runtime, opts}, id: opts[:name])
    Polianka.TestLease.hold(opts[:name], topics)
    {pid, opts[:name]}
  end

  defp seed_legacy(root, rows) do
    File.mkdir_p!(root)
    db = Polianka.EdgeStore.open(Path.join(root, "runtime.db"))

    sessions =
      Map.new(rows, fn r ->
        id = r["session"]

        {id,
         r
         |> Map.delete("session")
         |> then(&Map.merge(%{"id" => id, "adopted" => true, "status" => "starting", "at" => 0}, &1))}
      end)

    :ok = Polianka.EdgeStore.kv_put(db, "sessions", sessions)
    Polianka.EdgeStore.close(db)
  end

  # a start that blocks (the launch in flight) until the test sends :go
  defp hold(me, o) do
    send(me, {:start, o, self()})

    receive do
      :go -> {:ok, self()}
    after
      5_000 -> {:ok, self()}
    end
  end

  defp wait_status(rt, sid, want, n \\ 100) do
    cond do
      Runtime.sessions(rt)[sid]["status"] == want ->
        :ok

      n == 0 ->
        flunk("#{sid} never became #{want}: #{inspect(Runtime.sessions(rt)[sid]["status"])}")

      true ->
        Process.sleep(20)
        wait_status(rt, sid, want, n - 1)
    end
  end

  defp poll_until(fun, ok?, n \\ 100) do
    v = fun.()

    cond do
      ok?.(v) ->
        v

      n == 0 ->
        flunk("never became ready: #{inspect(v)}")

      true ->
        Process.sleep(20)
        poll_until(fun, ok?, n - 1)
    end
  end

  defp flush_fake do
    receive do
      {:fake, _} -> flush_fake()
    after
      0 -> :ok
    end
  end

  defp spawn_cmd(sid, extra \\ %{}),
    do:
      Map.merge(
        %{
          "op" => "spawn",
          "session" => sid,
          "topic" => "t1",
          "role" => "worker",
          "name" => "w",
          "spawn" => %{"task" => "do it", "done_when" => "done"}
        },
        extra
      )

  test "C29: studio checkpoint at the first edit (once per turn), chip at turn end, studio_undo restores the files",
       c do
    # studio_undo runs its git work inside the runtime call; a loaded 8-BEAM run can exceed the 5 s default
    Application.put_env(:polianka, :runtime_call_ms, 30_000)
    on_exit(fn -> Application.delete_env(:polianka, :runtime_call_ms) end)
    {_, rt} = start(c)

    Runtime.handle(
      rt,
      spawn_cmd("st1", %{"mode" => "studio", "spawn" => %{"task" => "do it", "done_when" => "done", "mode" => "studio"}})
    )

    assert_receive {:start, o}
    repo = o[:cwd]
    g = fn args -> {_, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true) end
    g.(["init", "-q"])
    g.(["config", "user.email", "t@t"])
    g.(["config", "user.name", "t"])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    g.(["add", "a.txt"])
    g.(["commit", "-qm", "init"])
    Runtime.turn_started(rt, "st1")
    _ = Runtime.sessions(rt)
    # turn start alone takes no checkpoint: Lili's edits before the agent's first edit are not its turn
    assert Runtime.sessions(rt)["st1"]["studio_open"] == nil
    assert %{"before" => _} = Polianka.Session.Server.studio_checkpoint("st1", rt)
    assert Polianka.Session.Server.studio_checkpoint("st1", rt) == nil
    File.write!(Path.join(repo, "a.txt"), "one\ntwo\n")
    File.write!(Path.join(repo, "b.txt"), "new\n")

    assert %{"accepted" => false, "error" => "refused: busy" <> _} =
             Runtime.handle(rt, %{"op" => "studio_undo", "session" => "st1"})

    Runtime.turn_ended(rt, "st1")
    # the turn's git work runs in a background task; under a loaded 8-BEAM run it can take more than 5 s
    assert_receive {:pub, "st1", "t1", %{"type" => "studio.turn", "payload" => %{"op" => "changed", "n" => 1}}}, 15_000
    _ = Runtime.sessions(rt)
    File.write!(Path.join(repo, "b.txt"), "newer\n")

    assert %{"accepted" => false, "error" => "refused: conflict" <> _} =
             Runtime.handle(rt, %{"op" => "studio_undo", "session" => "st1"})

    assert %{"accepted" => true, "n" => 1, "files" => files} =
             Runtime.handle(rt, %{"op" => "studio_undo", "session" => "st1", "args" => %{"force" => true}})

    assert Enum.sort(files) == ["a.txt", "b.txt"]
    assert File.read!(Path.join(repo, "a.txt")) == "one\n" and not File.exists?(Path.join(repo, "b.txt"))
    assert_receive {:pub, "st1", "t1", %{"type" => "studio.turn", "payload" => %{"op" => "undone", "restored" => _}}}
    assert_receive {:fake, {:send_message, "st1", "[polianka.studio_undo] Lili undid your turn 1" <> _}}, 15_000

    assert %{"accepted" => false, "error" => "invalid_args: not_found" <> _} =
             Runtime.handle(rt, %{"op" => "studio_undo", "session" => "st1"})
  end

  test "C12: register_process adds a process node, reuses it by name+parent, process_status updates it", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("par"))

    id =
      Runtime.register_process(rt, %{
        "name" => "dev",
        "mode" => "run",
        "parent" => "par",
        "process" => %{"cmd" => "npm run dev"}
      })

    assert_receive {:pub, ^id, "t1",
                    %{
                      "type" => "session.spawned",
                      "payload" => %{"via" => "treevee", "session" => %{"kind" => "process"}}
                    }}

    assert :ok = Runtime.process_status(rt, id, "stopped", String.duplicate("x", 200), %{"exit" => 0})
    s = Runtime.sessions(rt)[id]
    assert s["status"] == "stopped" and String.length(s["status_detail"]) == 120 and s["stopped_at"]
    assert s["process"] == %{"cmd" => "npm run dev", "exit" => 0}
    assert ^id = Runtime.register_process(rt, %{"name" => "dev", "parent" => "par", "process" => %{"cmd" => "x"}})
    s = Runtime.sessions(rt)[id]
    assert s["status"] == "working" and s["status_detail"] == "starting" and s["stopped_at"] == nil
  end

  test "start card: a message sent while the child is starting waits behind its task card (first prompt)", c do
    me = self()

    {_, rt} =
      start(c,
        start: fn o ->
          send(me, {:start, o, self()})
          receive do: (:go -> {:ok, self()})
        end
      )

    Runtime.handle(
      rt,
      spawn_cmd("sc1", %{
        "spawn" => %{"task" => "build the thing", "done_when" => "tests pass", "access" => %{"net" => true}}
      })
    )

    assert_receive {:start, _, starter}

    assert %{"accepted" => true, "queued" => true} =
             Runtime.handle(rt, %{
               "op" => "rpc",
               "session" => "sc1",
               "actor" => "agent",
               "rpc" => %{"type" => "follow_up", "message" => "hub_send hello"}
             })

    refute_received {:fake, {:send_message, "sc1", _}}
    send(starter, :go)
    assert_receive {:fake, {:send_message, "sc1", "[polianka task] w" <> card}}, 15_000
    assert card =~ "build the thing" and card =~ "## Done when\ntests pass" and card =~ "## Access"
    assert_receive {:fake, {:send_message, "sc1", msg}}, 15_000
    assert msg =~ "hub_send hello"
    assert Runtime.sessions(rt)["sc1"]["pending_rpc"] == nil
  end

  test "J46: spawn applies its model and thinking level before the task card", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("mt1", %{"model" => "openai/gpt-5", "thinking" => "high"}))
    assert_receive {:fake, {:request, "mt1", %{req: "set_model", model: "openai:gpt-5"}}}
    assert_receive {:fake, {:request, "mt1", %{req: "set_reasoning_effort", effort: "high"}}}
    assert_receive {:fake, {:send_message, "mt1", _card}}
  end

  defmodule SlowConnect do
    @moduledoc false
    # a session still :connecting: raw requests are refused until the third try (as Session.Server does)
    def send_message(id, text), do: FakeSession.send_message(id, text)

    def request(id, body) do
      n = :counters.get(:persistent_term.get({__MODULE__, :c}), 1)
      :counters.add(:persistent_term.get({__MODULE__, :c}), 1, 1)
      send(:persistent_term.get({FakeSession, :test}), {:try, id, n, body})
      if n < 2, do: {:error, {:not_connected, :connecting}}, else: FakeSession.request(id, body)
    end
  end

  test "a spawn's model and thinking wait for the session to connect instead of being dropped", c do
    :persistent_term.put({SlowConnect, :c}, :counters.new(1, []))
    Application.put_env(:polianka, :restore_model_poll_ms, 10)
    on_exit(fn -> Application.delete_env(:polianka, :restore_model_poll_ms) end)
    {_, rt} = start(c, session: SlowConnect)
    Runtime.handle(rt, spawn_cmd("mt2", %{"model" => "anthropic/claude-sonnet-5-5", "thinking" => "high"}))
    assert_receive {:try, "mt2", 0, %{req: "set_model"}}
    assert_receive {:try, "mt2", 1, %{req: "set_model"}}
    assert_receive {:fake, {:request, "mt2", %{req: "set_model", model: "claude:claude-sonnet-5-5"}}}, 15_000
    assert_receive {:fake, {:request, "mt2", %{req: "set_reasoning_effort", effort: "high"}}}, 15_000
    assert_receive {:fake, {:send_message, "mt2", _card}}, 15_000
  end

  test "a spawn without a model shows the default jcode will run (config.toml), with the planned thinking", c do
    home = Path.join(c.root, "home")
    File.mkdir_p!(home)

    File.write!(
      Path.join(home, "config.toml"),
      "[display]\nx = 1\n[provider]\ndefault_provider = \"openai\"\ndefault_model = \"gpt-5.5\"\n"
    )

    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("dm1", %{"spawn" => nil, "thinking" => "medium"}))

    assert_receive {:pub, "dm1", "t1",
                    %{"type" => "session.status", "payload" => %{"model" => "openai/gpt-5.5", "thinking" => "medium"}}}

    # the planned model and thinking are sent at start: jcode's seeded home default (opus, low) never runs
    assert_receive {:fake, {:request, "dm1", %{req: "set_model", model: "openai:gpt-5.5"}}}, 15_000
    assert_receive {:fake, {:request, "dm1", %{req: "set_reasoning_effort", effort: "medium"}}}, 15_000
  end

  test "a spawn without thinking plans the table's effort for its model, never the home config's low", c do
    home = Path.join(c.root, "home")
    File.mkdir_p!(home)

    File.write!(
      Path.join(home, "config.toml"),
      "[provider]\ndefault_provider = \"claude\"\ndefault_model = \"claude-sonnet-5-5\"\nanthropic_reasoning_effort = \"low\"\n"
    )

    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("de1", %{"spawn" => nil}))
    Runtime.handle(rt, spawn_cmd("de2", %{"spawn" => nil, "parent" => "de1"}))

    assert_receive {:pub, "de1", "t1",
                    %{
                      "type" => "session.status",
                      "payload" => %{"model" => "claude/claude-sonnet-5-5", "thinking" => "high"}
                    }}

    assert_receive {:fake, {:request, "de1", %{req: "set_reasoning_effort", effort: "high"}}}, 15_000

    assert_receive {:pub, "de2", "t1",
                    %{
                      "type" => "session.status",
                      "payload" => %{"model" => "claude/claude-sonnet-5-5", "thinking" => "high"}
                    }}

    assert_receive {:fake, {:request, "de2", %{req: "set_reasoning_effort", effort: "high"}}}, 15_000
    refute_receive {:fake, {:request, _, %{req: "set_reasoning_effort", effort: "low"}}}, 100
  end

  test "an Opus 5.5 spawn without thinking sends medium, not the low jcode runs by default", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("op1", %{"spawn" => nil, "model" => "anthropic/claude-opus-5-5"}))
    assert_receive {:pub, "op1", "t1", %{"type" => "session.status", "payload" => %{"thinking" => "medium"}}}
    assert_receive {:fake, {:request, "op1", %{req: "set_reasoning_effort", effort: "medium"}}}, 15_000
  end

  test "an explicit spawn effort is the effort the session plans and sends", c do
    {_, rt} = start(c)

    Runtime.handle(
      rt,
      spawn_cmd("ef1", %{
        "model" => "anthropic/claude-haiku-5-5",
        "spawn" => %{"task" => "do it", "done_when" => "done", "effort" => "medium"}
      })
    )

    assert_receive {:pub, "ef1", "t1", %{"type" => "session.status", "payload" => %{"thinking" => "medium"}}}
    assert_receive {:fake, {:request, "ef1", %{req: "set_reasoning_effort", effort: "medium"}}}, 15_000
  end

  test "a child spawned without a model gets the default, not its parent's model", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("pm1", %{"spawn" => nil, "model" => "anthropic/claude-opus-5"}))
    Runtime.handle(rt, spawn_cmd("km1", %{"spawn" => nil, "parent" => "pm1"}))
    assert_receive {:pub, "km1", "t1", %{"type" => "session.status", "payload" => %{"model" => model}}}
    refute model == "anthropic/claude-opus-5"
  end

  test "with no config anywhere the default is Haiku 5.5 at xhigh", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("hx1", %{"spawn" => nil}))

    assert_receive {:pub, "hx1", "t1",
                    %{
                      "type" => "session.status",
                      "payload" => %{"model" => "claude/claude-haiku-5-5", "thinking" => "xhigh"}
                    }}

    assert_receive {:fake, {:request, "hx1", %{req: "set_model", model: "claude:claude-haiku-5-5"}}}, 15_000
    assert_receive {:fake, {:request, "hx1", %{req: "set_reasoning_effort", effort: "xhigh"}}}, 15_000
  end

  test "a child's copied config takes the planned effort; a symlink becomes a copy and the manager's file is untouched" do
    base = Path.join(System.tmp_dir!(), "pe-pin-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    mgr = Path.join(base, "mgr.toml")
    File.write!(mgr, "[provider]\nanthropic_reasoning_effort = \"low\"\n")
    home = Path.join(base, "home")
    File.mkdir_p!(home)
    cfg = Path.join(home, "config.toml")
    File.ln_s!(mgr, cfg)
    assert :ok = Runtime.pin_effort(home, "high")
    assert {:ok, %{type: :regular}} = File.lstat(cfg)
    assert File.read!(cfg) == "[provider]\nanthropic_reasoning_effort = \"high\"\n"
    assert File.read!(mgr) == "[provider]\nanthropic_reasoning_effort = \"low\"\n"
  end

  test "a config without an effort line, or no planned effort, is left as it is" do
    base = Path.join(System.tmp_dir!(), "pe-pin2-#{System.unique_integer([:positive])}")
    home = Path.join(base, "home")
    File.mkdir_p!(home)
    cfg = Path.join(home, "config.toml")
    File.write!(cfg, "x = 1\n")
    assert :ok = Runtime.pin_effort(home, "high")
    assert File.read!(cfg) == "x = 1\n"
    File.write!(cfg, "anthropic_reasoning_effort = \"low\"\n")
    assert :ok = Runtime.pin_effort(home, nil)
    assert File.read!(cfg) == "anthropic_reasoning_effort = \"low\"\n"
  end

  test "a valid stored level maps minimal to low and off to none; a blank or unsendable level sends nothing" do
    assert Runtime.launch_effort(%{"thinking" => "high"}) == "high"
    assert Runtime.launch_effort(%{"thinking" => "minimal"}) == "low"
    assert Runtime.launch_effort(%{"thinking" => "off", "model" => "claude/claude-sonnet-5-5"}) == "none"
    assert Runtime.launch_effort(%{"thinking" => "off"}) == nil
    assert Runtime.launch_effort(%{"thinking" => "off", "model" => "claude/claude-opus-5-5"}) == nil
    assert Runtime.launch_effort(%{"thinking" => ""}) == nil
    assert Runtime.launch_effort(%{"thinking" => "", "model" => "claude/claude-opus-5-5"}) == nil
    assert Runtime.launch_effort(%{}) == nil
  end

  test "a model switch for a session that is not running is recorded for its next start and shown at once", c do
    {_, rt} = start(c, start: fn _ -> {:error, :boom} end)
    Runtime.handle(rt, spawn_cmd("nm1", %{"spawn" => nil}))
    assert_receive {:pub, "nm1", "t1", %{"type" => "session.status", "payload" => %{"status" => "errored"}}}

    r =
      Runtime.handle(rt, %{
        "op" => "rpc",
        "session" => "nm1",
        "rpc" => %{"type" => "set_model", "provider" => "openai", "modelId" => "gpt-5", "level" => "high"}
      })

    assert %{"accepted" => true} = r

    assert get_in(r, ["result", "applies"]) == "next_start" or r["applies"] == "next_start" or
             inspect(r) =~ "next_start"

    assert_receive {:pub, "nm1", "t1",
                    %{"type" => "session.status", "payload" => %{"model" => "openai/gpt-5", "thinking" => "high"}}}

    assert %{"nm1" => %{"model" => "openai/gpt-5", "thinking" => "high"}} = Runtime.sessions(rt)
  end

  test "config_default_model reads [provider] only", c do
    File.mkdir_p!(c.root)

    File.write!(
      Path.join(c.root, "config.toml"),
      "[other]\ndefault_model = \"nope\"\n[provider]\ndefault_model = \"deepseek/deepseek-v4\"\n"
    )

    assert Runtime.config_default_model(c.root) == "deepseek/deepseek-v4"
    assert Runtime.config_default_model(Path.join(c.root, "missing")) == nil
  end

  test "config defaults are cached per file and re-read when the file changes", c do
    File.mkdir_p!(c.root)
    Application.put_env(:polianka, :config_ttl_ms, 0)
    on_exit(fn -> Application.delete_env(:polianka, :config_ttl_ms) end)
    path = Path.join(c.root, "config.toml")
    File.write!(path, "[provider]\ndefault_model = \"a\"\n")
    File.touch!(path, 1_700_000_000)
    assert Runtime.config_default_model(c.root) == "a"
    File.write!(path, "[provider]\ndefault_model = \"b\"\n")
    File.touch!(path, System.os_time(:second) + 10)
    assert Runtime.config_default_model(c.root) == "b"
  end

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
    # going live publishes no status of its own: the session server reports starting, then idle or working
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

  test "build workers take a tree of their repo, named after the session", c do
    me = self()
    repo = Path.join(c.root, "repo")

    {_, rt} =
      start(c,
        repo: repo,
        worktree: fn r, dest, br ->
          send(me, {:wt, r, dest, br})
          {:ok, dest}
        end
      )

    Runtime.handle(rt, spawn_cmd("s2", %{"mode" => "build"}))
    assert_receive {:wt, ^repo, dest, "polianka/wt/t1/w"}
    assert dest == Path.join([repo, "dev", "worktrees", "w"])
    assert_receive {:start, o}
    assert o[:cwd] == dest
  end

  test "research sessions get no tree: a folder under the repo's dev/sessions", c do
    me = self()
    repo = Path.join(c.root, "repo")

    {_, rt} =
      start(c,
        repo: repo,
        worktree: fn _, _, _ ->
          send(me, :tree_made)
          {:ok, "x"}
        end
      )

    Runtime.handle(rt, spawn_cmd("s3", %{"mode" => "research", "name" => "scout"}))
    assert_receive {:start, o}
    assert o[:cwd] == Path.join([repo, "dev", "sessions", "scout"])
    refute_received :tree_made
  end

  describe "children of a native folder topic (the manager's cwd is the project folder)" do
    # the segmentation-scorer failure: workers got an empty scratch folder and could not see the project
    defp manager_in(rt, folder) do
      Runtime.handle(rt, spawn_cmd("m1", %{"role" => "manager", "name" => "manager", "cwd" => folder, "mode" => nil}))
      recv_start("m1")
    end

    defp recv_start(sid) do
      receive do
        {:start, o} -> if o[:id] == sid, do: o, else: recv_start(sid)
      after
        5_000 -> flunk("no launch of #{sid}")
      end
    end

    test "a research child works in <folder>/dev/sessions/<name>, a folder with no git", c do
      folder = Path.join(c.root, "proj")
      File.mkdir_p!(Path.join(folder, "nested-repo"))
      File.write!(Path.join([folder, "nested-repo", "a.txt"]), "x")
      {_, rt} = start(c)
      manager_in(rt, folder)

      Runtime.handle(rt, spawn_cmd("s3", %{"mode" => "research", "name" => "scout"}))
      o = recv_start("s3")
      assert o[:cwd] == Path.join([folder, "dev", "sessions", "scout"])
      assert o[:repo] == folder
      # the project is reachable from the child's cwd
      assert File.read!(Path.join([o[:cwd], "..", "..", "..", "nested-repo", "a.txt"])) == "x"
    end

    test "a build child of a folder with no git gets a session folder, not a failed tree", c do
      folder = Path.join(c.root, "plain")
      File.mkdir_p!(folder)
      {_, rt} = start(c, worktree: fn _, _, _ -> flunk("no tree of a folder with no git") end)
      manager_in(rt, folder)

      Runtime.handle(rt, spawn_cmd("s4", %{"mode" => "build", "name" => "builder"}))
      o = recv_start("s4")
      assert o[:cwd] == Path.join([folder, "dev", "sessions", "builder"])
    end

    test "a manager folder that does not exist leaves the child on its scratch folder", c do
      {_, rt} = start(c)
      manager_in(rt, Path.join(c.root, "gone"))
      Runtime.handle(rt, spawn_cmd("s5", %{"mode" => "research", "name" => "scout"}))
      o = recv_start("s5")
      assert o[:cwd] == Path.join([c.root, "work", "s5"]) or String.contains?(o[:cwd], "/work/s5")
    end
  end

  test "a launch retried after the first one made its worktree reuses it (no :dest_exists)", c do
    repo = Path.join(c.root, "repo")
    wt = fn _repo, _dest, _br -> {:error, :dest_exists} end
    s = %{"id" => "wr1", "role" => "worker", "name" => "wr1", "mode" => "build", "topic" => "t1"}
    dest = Path.join([repo, "dev", "worktrees", "wr1"])
    File.mkdir_p!(dest)
    # a bare directory is not a checkout: the worktree call decides (and refuses)
    assert {:error, :dest_exists} = Runtime.workdir([repo: repo, worktree: wt], c.root, s)
    File.write!(Path.join(dest, ".git"), "gitdir: #{repo}/.git/worktrees/wr1\n")
    assert {:ok, ^dest} = Runtime.workdir([repo: repo, worktree: wt], c.root, s)
  end

  test "a session still launching is not 'stale' (no sandbox.json yet) and is never relaunched under its launch", c do
    me = self()

    stale = fn opts ->
      send(me, {:stale_check, opts[:id]})
      "no sandbox.json"
    end

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        root_watch_ms: 0,
        session: Polianka.Edge.RuntimeTest.CallSession,
        stale_fun: stale,
        start: fn o -> hold(me, o) end,
        reap: fn run -> send(me, {:reap, run}) end
      )

    Runtime.handle(rt, spawn_cmd("sl1"))
    assert_receive {:start, _, starter}, 15_000
    assert Runtime.sessions(rt)["sl1"]["status"] == "starting"
    # the root watch tick during the launch: not checked, so not marked for a relaunch
    Runtime.tick(rt)
    refute_receive {:stale_check, "sl1"}, 200
    refute_received {:stop, "sl1"}
    send(starter, :go)
    wait_status(rt, "sl1", "live")
    # settled: now it is checked like any live child
    Runtime.tick(rt)
    assert_receive {:stale_check, "sl1"}, 15_000
  end

  test "a session that goes live publishes no running or starting status of its own", c do
    me = self()
    {_, rt} = start(c, start: fn o -> hold(me, o) end)
    Runtime.handle(rt, spawn_cmd("sl2"))
    assert_receive {:start, _, starter}, 15_000

    drain = fn drain ->
      receive do
        {:pub, _, _, _} -> drain.(drain)
      after
        0 -> :ok
      end
    end

    drain.(drain)
    send(starter, :go)
    wait_status(rt, "sl2", "live")
    refute_received {:pub, "sl2", _, %{"type" => "session.status", "payload" => %{"status" => "running"}}}
    refute_received {:pub, "sl2", _, %{"type" => "session.status", "payload" => %{"status" => "starting"}}}
  end

  test "an access grant that lands while the child is launching waits for the launch, then relaunches it", c do
    me = self()
    eh = Path.join(c.root, "ehome")
    File.mkdir_p!(eh)
    File.write!(Path.join(eh, "auth.json"), "{}")

    {_, rt} =
      start(c,
        home: eh,
        restart_poll_ms: 10,
        session: Polianka.Edge.RuntimeTest.CallSession,
        start: fn o -> hold(me, o) end,
        reap: fn run -> send(me, {:reap, run}) end
      )

    Runtime.handle(rt, spawn_cmd("sl2"))
    assert_receive {:start, _, starter}, 15_000

    ask = %{
      "id" => "a_9",
      "session" => "sl2",
      "access" => %{
        "op" => "request",
        "session" => "sl2",
        "session_name" => "w",
        "proposed" => %{"write" => [Path.join(c.root, "out")]},
        "lines" => ["+ write"]
      }
    }

    Runtime.edge_send(rt, "t1", {:root_handler, :access, ask, %{"option" => "allow", "via" => "web"}})
    # the launch is still in flight: its session process must not be stopped under it
    refute_receive {:stop, "sl2"}, 300
    send(starter, :go)
    assert_receive {:stop, "sl2"}, 15_000
    assert_receive {:start, _, starter2}, 15_000
    send(starter2, :go)
    assert Runtime.sessions(rt)["sl2"]["status"] in ["live", "starting"]
  end

  test "five spawns at once on a busy host (worktree timeouts, slow start) all come up on their own", c do
    me = self()
    # a busy host: the per-repo worktree server answers one spawn at a time, and the first try of each
    # session times out (the call timeout of a queued spawn); the retry finds the checkout the late
    # first try made (its .git) and reuses it
    tries = :ets.new(:tries, [:public])
    gate = start_supervised!({Agent, fn -> :ok end}, id: :wt_gate)

    wt = fn _repo, dest, _br ->
      n = :ets.update_counter(tries, dest, 1, {dest, 0})
      Agent.get(gate, fn _ -> Process.sleep(30) end)
      File.mkdir_p!(dest)
      File.write!(Path.join(dest, ".git"), "gitdir: x\n")
      if n == 1, do: {:error, :timeout}, else: {:ok, dest}
    end

    start_fn = fn o ->
      Process.sleep(50)
      send(me, {:started, o[:id]})
      {:ok, self()}
    end

    {_, rt} = start(c, repo: c.root, worktree: wt, start: start_fn, launch_attempts: 4, launch_backoff_ms: 10)
    ids = for i <- 1..5, do: "bc#{i}"
    for id <- ids, do: Runtime.handle(rt, spawn_cmd(id, %{"mode" => "build", "name" => id}))
    for id <- ids, do: wait_status(rt, id, "live", 500)
    for id <- ids, do: assert_received({:started, ^id})
    assert Enum.all?(ids, &(Runtime.sessions(rt)[&1]["cwd"] =~ &1))
  end

  test "a start that fails is retried by itself before the spawn is declared failed", c do
    me = self()
    n = :counters.new(1, [])

    start_fn = fn o ->
      :counters.add(n, 1, 1)
      send(me, {:start, o})
      if :counters.get(n, 1) < 3, do: {:error, :timeout}, else: {:ok, self()}
    end

    {_, rt} = start(c, start: start_fn, launch_attempts: 4, launch_backoff_ms: 10)
    Runtime.handle(rt, spawn_cmd("rt1"))
    wait_status(rt, "rt1", "live", 300)
    assert :counters.get(n, 1) == 3
  end

  test "a start that keeps failing is declared failed after its attempts", c do
    me = self()

    {_, rt} =
      start(c,
        start: fn o ->
          send(me, {:start, o})
          {:error, :boom}
        end,
        launch_attempts: 2,
        launch_backoff_ms: 10
      )

    Runtime.handle(rt, spawn_cmd("rt2"))
    wait_status(rt, "rt2", "failed", 300)
    assert_received {:start, _}
    assert_received {:start, _}
    refute_received {:start, _}
  end

  describe "records lane A: session_run new starts through the machine daemon" do
    setup do
      store = Polianka.Records.ReconcilerKit.start_store(:event_store)
      daemon = :"daemon#{System.unique_integer([:positive])}"
      start_supervised!({Polianka.Machine.Daemon, name: daemon})
      %{store: store, daemon: daemon}
    end

    defp run_mode!(store, mode), do: {:ok, _} = Polianka.Records.Switch.set(store, "lili", "session_run", "t1", mode)

    defp failing(me), do: fn o -> send(me, {:start, o[:id]}) && {:error, :boom} end

    test "a failed start is tried once (no blind retry) and counted by the daemon", c do
      run_mode!(c.store, "new")
      me = self()

      {_, rt} =
        start(c,
          start: failing(me),
          launch_attempts: 4,
          launch_backoff_ms: 10,
          records_store: c.store,
          daemon: c.daemon
        )

      Runtime.handle(rt, spawn_cmd("dm1"))
      wait_status(rt, "dm1", "failed", 300)
      assert_received {:start, "dm1"}
      refute_received {:start, "dm1"}
      assert %{"dm1" => %{state: :down, fails: 1}} = Polianka.Machine.Daemon.info(c.daemon)
    end

    test "a quarantined session is not started at all", c do
      run_mode!(c.store, "new")
      me = self()
      for _ <- 1..2, do: Polianka.Machine.Daemon.start_session("dm2", server: c.daemon, start: fn -> {:error, :x} end)
      {_, rt} = start(c, start: failing(me), records_store: c.store, daemon: c.daemon)

      Runtime.handle(rt, spawn_cmd("dm2"))
      wait_status(rt, "dm2", "failed", 300)
      refute_received {:start, "dm2"}
      assert Runtime.sessions(rt)["dm2"]["error"] =~ "quarantined"
    end

    test "a good start marks the daemon running", c do
      run_mode!(c.store, "new")
      {_, rt} = start(c, records_store: c.store, daemon: c.daemon)
      Runtime.handle(rt, spawn_cmd("dm3"))
      wait_status(rt, "dm3", "live", 300)
      assert_received {:start, o}
      assert o[:id] == "dm3"
      assert Polianka.Machine.Daemon.running?("dm3", c.daemon)
    end

    for {mode, daemon} <- [{"old", :daemon}, {"new", :no_such_daemon}] do
      test "#{mode} mode with #{daemon} keeps the old retries", c do
        me = self()
        run_mode!(c.store, unquote(mode))
        daemon = if unquote(daemon) == :daemon, do: c.daemon, else: unquote(daemon)

        {_, rt} =
          start(c,
            start: failing(me),
            launch_attempts: 2,
            launch_backoff_ms: 10,
            records_store: c.store,
            daemon: daemon
          )

        Runtime.handle(rt, spawn_cmd("dm4"))
        wait_status(rt, "dm4", "failed", 300)
        assert_received {:start, "dm4"}
        assert_received {:start, "dm4"}
        assert Polianka.Machine.Daemon.info(c.daemon) == %{}
      end
    end
  end

  test "H3: a human message that started a session whose launch then failed is kept and sent with its next start", c do
    me = self()
    n = :counters.new(1, [])

    start_fn = fn o ->
      :counters.add(n, 1, 1)
      send(me, {:start, o})
      if :counters.get(n, 1) < 3, do: {:error, :boom}, else: {:ok, self()}
    end

    {_, rt} = start(c, start: start_fn, launch_attempts: 1, launch_backoff_ms: 10)
    Runtime.handle(rt, spawn_cmd("h3", %{"spawn" => nil}))
    wait_status(rt, "h3", "failed", 300)
    # the human message restarts it; that start fails too
    Runtime.handle(rt, %{
      "op" => "rpc",
      "session" => "h3",
      "actor" => "human",
      "rpc" => %{"type" => "prompt", "message" => "hello again"}
    })

    wait_status(rt, "h3", "failed", 300)
    refute_received {:fake, {:send_message, "h3", "hello again"}}
    assert [%{held: true}] = Queue.snapshot("session:h3")
    # the next start (Resume) brings the message with it, once
    assert %{"accepted" => true} = Runtime.handle(rt, %{"op" => "resume", "node" => "h3"})
    assert_receive {:fake, {:send_message, "h3", "hello again"}}, 15_000
    wait_status(rt, "h3", "live", 300)
    assert [] = Queue.snapshot("session:h3")
    refute_receive {:fake, {:send_message, "h3", "hello again"}}, 200
  end

  test "H8: a message queued behind a starting session turns its bubble to failed when the launch fails", c do
    me = self()

    {_, rt} =
      start(c,
        start: fn o ->
          send(me, {:start, o, self()})
          receive do: (:go -> {:error, :boom})
        end,
        launch_attempts: 1
      )

    Runtime.handle(rt, spawn_cmd("h8", %{"spawn" => nil}))
    assert_receive {:start, _, starter}

    assert %{"accepted" => true, "queued" => true} =
             Runtime.handle(rt, %{
               "id" => "c8",
               "op" => "rpc",
               "session" => "h8",
               "actor" => "human",
               "rpc" => %{"type" => "prompt", "message" => "hi"}
             })

    send(starter, :go)

    assert_receive {:pub, "h8", "t1", %{"type" => "input.delivered", "payload" => %{"how" => "failed", "cmd" => "c8"}}},
                   15_000

    assert Runtime.sessions(rt)["h8"]["pending_rpc"] == nil
  end

  test "spawn failure is recorded and published", c do
    {_, rt} = start(c, start: fn _ -> {:error, :boom} end)
    Runtime.handle(rt, spawn_cmd("s3"))
    assert_receive {:pub, "s3", "t1", %{"type" => "session.status", "payload" => %{"status" => "errored"}}}
    assert %{"s3" => %{"status" => "failed"}} = Runtime.sessions(rt)

    assert %{"accepted" => false} =
             Runtime.handle(rt, %{"op" => "rpc", "session" => "s3", "rpc" => %{"type" => "prompt", "message" => "x"}})
  end

  test "Lili's prompt is noted for the human-input gates before it is sent; agent messages are not", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}

    Runtime.handle(rt, %{
      "op" => "rpc",
      "session" => "s1",
      "actor" => "human",
      "rpc" => %{"type" => "prompt", "message" => "okay mark it done"}
    })

    assert_receive {:fake, {:note_human, "s1", "okay mark it done"}}
    assert_receive {:fake, {:send_message, "s1", _}}

    Runtime.handle(rt, %{
      "op" => "rpc",
      "session" => "s1",
      "actor" => "agent",
      "rpc" => %{"type" => "follow_up", "message" => "[from w] done"}
    })

    assert_receive {:fake, {:send_message, "s1", _}}
    refute_received {:fake, {:note_human, _, "[from w] done"}}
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

    ok.(%{
      "op" => "set_model",
      "node" => "s1",
      "args" => %{"type" => "set_model", "provider" => "p", "modelId" => "m", "level" => "high"}
    })

    assert_receive {:fake, {:request, "s1", %{req: "set_model", model: "p:m"}}}
    assert_receive {:fake, {:request, "s1", %{req: "set_reasoning_effort", effort: "high"}}}
    ok.(%{"op" => "rpc", "node" => "s1", "args" => %{"rpc" => %{"type" => "set_thinking_level", "level" => "low"}}})
    assert_receive {:fake, {:request, "s1", %{req: "set_reasoning_effort", effort: "low"}}}

    assert %{"accepted" => false, "error" => "unknown session" <> _} =
             Runtime.handle(rt, %{"op" => "rpc", "node" => "nope"})
  end

  test "answer_ask answers a pending question, else delivers the answer message", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}
    Runtime.handle(rt, %{"op" => "answer_ask", "node" => "s1", "args" => %{"ask" => "a1", "text" => "yes"}})
    assert_receive {:fake, {:answer, "s1", text, "a1"}}
    assert text =~ "[polianka answer] a1" and text =~ ~s(Lili answered: "yes")
    assert_receive {:fake, {:send_message, "s1", ^text}}
    assert Prompts.answer_text(%{"ask" => "a2", "option" => "B"}) =~ "Lili chose B"
  end

  test "bugs.md #6: answer_ask names the card's linked tool call", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}

    Runtime.handle(rt, %{
      "op" => "answer_ask",
      "node" => "s1",
      "args" => %{"ask" => "aq-x", "text" => "yes", "ask_record" => %{"call_id" => "j/e/sdk-3"}}
    })

    assert_receive {:fake, {:answer, "s1", _, "j/e/sdk-3"}}
  end

  test "complete after_turn waits for the turn end and completes descendants (C43)", c do
    :persistent_term.put({FakeSession, :status}, :working)
    on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
    {_, rt} = start(c, restart_poll_ms: 20)
    Runtime.handle(rt, spawn_cmd("p1", %{"spawn" => nil}))
    Runtime.handle(rt, spawn_cmd("k1", %{"spawn" => nil, "parent" => "p1"}))
    assert_receive {:start, _}
    assert_receive {:start, _}
    Process.sleep(20)

    r =
      Runtime.handle(rt, %{
        "op" => "complete_session",
        "node" => "p1",
        "args" => %{"when" => "after_turn", "children" => "complete", "outcome" => "ok"}
      })

    assert %{"pending" => true} = r
    refute_receive {:stop, _}, 100

    assert %{"p1" => %{"completing" => %{"outcome" => "ok"}}, "k1" => %{"completing" => %{"parent_completed" => "p1"}}} =
             Runtime.sessions(rt)

    :persistent_term.put({FakeSession, :status}, :idle)
    assert_receive {:stop, "p1"}, 15_000
    assert_receive {:stop, "k1"}, 15_000
    assert_receive {:pub, "p1", "t1", %{"type" => "session.completed", "payload" => %{"outcome" => "ok"}}}
    assert_receive {:pub, "k1", "t1", %{"type" => "session.completed", "payload" => %{"parent_completed" => "p1"}}}
    assert %{"p1" => %{"status" => "completed"}, "k1" => %{"status" => "completed"}} = Runtime.sessions(rt)
    # idle or when=now: at once
    Runtime.handle(rt, spawn_cmd("s3", %{"spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(20)

    assert %{"status" => "completed"} =
             Runtime.handle(rt, %{"op" => "complete_session", "node" => "s3", "args" => %{"when" => "after_turn"}})

    assert_receive {:stop, "s3"}
  end

  test "C17: first_turn_at recorded once; resume resends the task card only when no turn ran", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("k1"))
    Runtime.handle(rt, spawn_cmd("k2"))
    assert_receive {:fake, {:send_message, "k1", _}}
    assert_receive {:fake, {:send_message, "k2", _}}
    Process.sleep(20)
    Runtime.turn_started(rt, "k1")
    t1 = Runtime.sessions(rt)["k1"]["first_turn_at"]
    assert is_binary(t1)
    Runtime.turn_started(rt, "k1")
    assert Runtime.sessions(rt)["k1"]["first_turn_at"] == t1
    for s <- ~w(k1 k2), do: Runtime.handle(rt, %{"op" => "kill", "node" => s})
    for s <- ~w(k1 k2), do: Runtime.handle(rt, %{"op" => "resume", "node" => s})
    assert_receive {:fake, {:send_message, "k2", card}}, 15_000
    assert card =~ "do it"
    refute_receive {:fake, {:send_message, "k1", _}}, 200
  end

  test "B071: a resume whose start fails leaves the session failed and its parked text queued", c do
    me = self()
    n = :counters.new(1, [])

    start_fn = fn o ->
      :counters.add(n, 1, 1)
      send(me, {:start, o})
      if :counters.get(n, 1) < 2, do: {:ok, self()}, else: {:error, :boom}
    end

    {_, rt} = start(c, start: start_fn)
    Runtime.handle(rt, spawn_cmd("rf1"))
    assert_receive {:start, _}
    Runtime.handle(rt, %{"op" => "kill", "node" => "rf1"})
    Runtime.handle(rt, %{"op" => "resume", "node" => "rf1"})
    wait_status(rt, "rf1", "failed", 300)
    assert Runtime.sessions(rt)["rf1"]["status"] == "failed"
  end

  test "C39: JobsFeed rows become the session's work snapshot; unchanged or killed sessions keep theirs", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("w1", %{"spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(20)

    rows = [
      %{"kind" => "agent", "name" => "fixer", "status" => "running"},
      %{"kind" => "task", "name" => "build", "status" => "running"},
      %{"kind" => "task", "name" => "old", "status" => "done"}
    ]

    Polianka.Edge.Runtime.JobsFeed.work_update(rt, "w1", rows)
    assert %{"agents" => ["fixer"], "jobs" => ["build"], "tool" => nil} = Runtime.sessions(rt)["w1"]["work"]
    Runtime.handle(rt, %{"op" => "kill", "node" => "w1"})
    Polianka.Edge.Runtime.JobsFeed.work_update(rt, "w1", [])
    assert %{"agents" => ["fixer"]} = Runtime.sessions(rt)["w1"]["work"]
  end

  test "TS children.ts:2694: Lili's message starts an errored session; an agent's does not", c do
    me = self()

    {_, rt} =
      start(c,
        start: fn o ->
          send(me, {:start, o})
          if :persistent_term.get({__MODULE__, :fail}, true), do: {:error, :boom}, else: {:ok, self()}
        end
      )

    :persistent_term.put({__MODULE__, :fail}, true)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(30)
    assert %{"status" => "failed"} = Runtime.sessions(rt)["s1"]

    assert %{"accepted" => false} =
             Runtime.handle(rt, %{
               "op" => "send",
               "session" => "s1",
               "actor" => "agent",
               "type" => "prompt",
               "message" => "x"
             })

    refute_receive {:start, _}, 50
    :persistent_term.put({__MODULE__, :fail}, false)

    assert %{"accepted" => true, "pending" => true} =
             Runtime.handle(rt, %{
               "op" => "send",
               "session" => "s1",
               "actor" => "human",
               "type" => "prompt",
               "message" => "try again"
             })

    assert_receive {:start, o}
    assert o[:id] == "s1"
    assert_receive {:fake, {:send_message, "s1", "try again"}}
    assert_receive {:pub, "s1", "t1", %{"type" => "input.received"}}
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

    assert %{"status" => "completed"} =
             Runtime.handle(rt, %{"op" => "complete_session", "node" => "s2", "args" => %{"outcome" => "ok"}})

    assert_receive {:stop, "s2"}
    assert_receive {:pub, "s2", "t1", %{"type" => "session.completed", "payload" => %{"outcome" => "ok"}}}

    assert %{"accepted" => true} = Runtime.handle(rt, %{"op" => "resume", "node" => "s1"})
    assert_receive {:start, o}
    assert o[:id] == "s1"
    assert_receive {:pub, "s1", "t1", %{"type" => "session.resumed"}}
    assert %{"s1" => %{"status" => "live"}, "s2" => %{"status" => "completed"}} = Runtime.sessions(rt)
    assert %{"accepted" => false} = Runtime.handle(rt, %{"op" => "nope"})
  end

  test "Lili's message resumes a killed session and is delivered; a manager message does not resume it", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("k1", %{"spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(20)

    assert %{"status" => "killed"} = Runtime.handle(rt, %{"op" => "kill", "node" => "k1"})
    assert_receive {:stop, "k1"}

    # manager, system and agent messages (wakes included) are refused: the killed session stays killed
    for actor <- ["manager", "system", "agent"] do
      Runtime.handle(rt, %{
        "op" => "rpc",
        "session" => "k1",
        "actor" => actor,
        "rpc" => %{"type" => "prompt", "message" => "wake"}
      })
    end

    refute_receive {:start, _}, 200
    refute_received {:fake, {:send_message, "k1", "wake"}}
    assert %{"k1" => %{"status" => "killed"}} = Runtime.sessions(rt)

    # Lili's own message (web) resumes it and is delivered
    assert %{"pending" => true} =
             Runtime.handle(rt, %{
               "op" => "rpc",
               "session" => "k1",
               "actor" => "human",
               "via" => "web",
               "rpc" => %{"type" => "prompt", "message" => "back again"}
             })

    assert_receive {:start, o}, 1_000
    assert o[:id] == "k1"
    assert_receive {:fake, {:send_message, "k1", "back again"}}, 15_000
    wait_status(rt, "k1", "live", 300)
    assert %{"k1" => %{"status" => "live"}} = Runtime.sessions(rt)
  end

  # a slow stop (terminate writes the session to disk) must not hold the runtime: the ✔ answer and the
  # sidebar update come back at once, the stop finishes after
  test "complete answers at once while a slow stop runs off the runtime", c do
    me = self()

    {_, rt} =
      start(c,
        stop: fn id ->
          Process.sleep(1_500)
          send(me, {:stop, id})
          :ok
        end
      )

    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(20)

    {us, reply} =
      :timer.tc(fn ->
        Runtime.handle(rt, %{"op" => "complete_session", "node" => "s1", "args" => %{"outcome" => "ok"}})
      end)

    assert %{"status" => "completed"} = reply
    assert us < 300_000, "complete took #{div(us, 1000)} ms"
    assert_receive {:pub, "s1", "t1", %{"type" => "session.completed"}}, 300
    assert_receive {:stop, "s1"}, 15_000
  end

  # a reopen that lands while the stop still runs resumes the session once the stop is done
  test "reopen during a slow stop resumes after the stop finishes", c do
    me = self()

    {_, rt} =
      start(c,
        stop: fn id ->
          Process.sleep(800)
          send(me, {:stop, id})
          :ok
        end
      )

    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(20)

    assert %{"status" => "completed"} =
             Runtime.handle(rt, %{"op" => "complete_session", "node" => "s1", "args" => %{"outcome" => "ok"}})

    assert %{"accepted" => true, "reopened" => true} = Runtime.handle(rt, %{"op" => "reopen_session", "node" => "s1"})
    assert_receive {:stop, "s1"}, 15_000
    assert_receive {:start, o}, 15_000
    assert o[:id] == "s1"
    assert_receive {:pub, "s1", "t1", %{"type" => "session.resumed"}}
    assert %{"s1" => %{"status" => "live"}} = Runtime.sessions(rt)
  end

  test "R9: session_delta and ledger_delta reach the manager's next prompt as hidden notes", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("m1", %{"role" => "manager", "name" => "mgr", "spawn" => nil}))
    Runtime.handle(rt, spawn_cmd("s1", %{"name" => "calib-fix", "spawn" => nil}))
    assert_receive {:start, _}
    assert_receive {:start, _}
    Process.sleep(20)
    # a busy manager: notes wait for the turn to settle (or its next prompt)
    Runtime.turn_started(rt, "m1")

    assert %{"status" => "completed"} =
             Runtime.handle(rt, %{"op" => "complete_session", "node" => "s1", "args" => %{"outcome" => "fixed"}})

    assert %{"accepted" => true} =
             Runtime.handle(rt, %{
               "op" => "ledger",
               "node" => "s1",
               "topic" => "t1",
               "args" => %{"op" => "append", "entry" => %{"id" => "L1", "type" => "decision", "text" => "use v2"}}
             })

    assert %{"reopened" => true} = Runtime.handle(rt, %{"op" => "reopen_session", "node" => "s1"})
    # no turn is triggered by the notes
    refute_receive {:fake, {:send_message, "m1", _}}, 100
    assert [_, _, _] = Runtime.sessions(rt)["m1"]["notes"]
    Runtime.handle(rt, %{"op" => "rpc", "node" => "m1", "rpc" => %{"type" => "prompt", "message" => "hi"}})
    assert_receive {:fake, {:send_message, "m1", text}}, 15_000
    assert text =~ "✔ calib-fix complete: fixed"
    assert text =~ "[polianka] Ledger update (binding like your ledger card):\n+ decision [L1] use v2"
    assert text =~ "↺ calib-fix reopened"
    assert String.ends_with?(text, "\n\nhi")
    assert Runtime.sessions(rt)["m1"]["notes"] == []
    Runtime.handle(rt, %{"op" => "rpc", "node" => "m1", "rpc" => %{"type" => "prompt", "message" => "again"}})
    assert_receive {:fake, {:send_message, "m1", "again"}}, 15_000
  end

  test "B067/B072: notes whose send failed are queued again in front of newer ones, a delivered send keeps them gone",
       c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("m1", %{"role" => "manager", "name" => "mgr", "spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(20)
    st = :sys.get_state(TopicEdge.whereis(rt, "t1"))
    sent = [%{"kind" => "k", "text" => "old1"}, %{"kind" => "k", "text" => "old2"}]
    newer = %{"kind" => "k", "text" => "newer"}
    Ops.update(st, "m1", %{"notes" => [newer]})

    # delivered: nothing comes back
    assert :ok = Notes.requeue_unless_sent(st, "m1", sent, :ok)
    assert Runtime.sessions(rt)["m1"]["notes"] == [newer]

    # failed (the session process was gone, or the send errored): back in front of the newer note
    assert :error = Notes.requeue_unless_sent(st, "m1", sent, :error)
    assert Runtime.sessions(rt)["m1"]["notes"] == sent ++ [newer]
    assert {:error, :x} = Notes.requeue_unless_sent(st, "m1", [newer], {:error, :x})
    assert Runtime.sessions(rt)["m1"]["notes"] == [newer] ++ sent ++ [newer]
  end

  test "B067/B072 (u): a note added while a requeue lands is appended, not overwritten", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("m1", %{"role" => "manager", "name" => "mgr", "spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(20)
    st = :sys.get_state(TopicEdge.whereis(rt, "t1"))
    # a turn is running, so add_note only queues (no drain)
    Runtime.turn_started(rt, "m1")
    Process.sleep(20)
    st = Ops.update(st, "m1", %{"notes" => [%{"kind" => "k", "text" => "first"}]})
    # the requeue of an earlier failed send arrives after add_note read the row, as a merge on the live row
    Notes.requeue_unless_sent(st, "m1", [%{"kind" => "k", "text" => "requeued"}], :error)
    Notes.add_note(st, "m1", "k", "added")
    texts = for n <- Runtime.sessions(rt)["m1"]["notes"], do: n["text"]
    assert texts == ["requeued", "first", "added"]
  end

  test "B163: notes also reach a prompt sent without a type", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("m1", %{"role" => "manager", "name" => "mgr", "spawn" => nil}))
    Runtime.handle(rt, spawn_cmd("s1", %{"name" => "calib-fix", "spawn" => nil}))
    assert_receive {:start, _}
    assert_receive {:start, _}
    Process.sleep(20)
    # a busy manager: notes wait for the turn to settle (or its next prompt)
    Runtime.turn_started(rt, "m1")

    assert %{"status" => "completed"} =
             Runtime.handle(rt, %{"op" => "complete_session", "node" => "s1", "args" => %{"outcome" => "fixed"}})

    assert %{"accepted" => true} =
             Runtime.handle(rt, %{
               "op" => "ledger",
               "node" => "s1",
               "topic" => "t1",
               "args" => %{"op" => "append", "entry" => %{"id" => "L1", "type" => "decision", "text" => "use v2"}}
             })

    assert %{"reopened" => true} = Runtime.handle(rt, %{"op" => "reopen_session", "node" => "s1"})
    # no turn is triggered by the notes
    refute_receive {:fake, {:send_message, "m1", _}}, 100
    assert [_, _, _] = Runtime.sessions(rt)["m1"]["notes"]
    Runtime.handle(rt, %{"op" => "rpc", "node" => "m1", "rpc" => %{"message" => "hi"}})
    assert_receive {:fake, {:send_message, "m1", text}}, 15_000
    assert text =~ "✔ calib-fix complete: fixed"
    assert text =~ "[polianka] Ledger update (binding like your ledger card):\n+ decision [L1] use v2"
    assert text =~ "↺ calib-fix reopened"
    assert String.ends_with?(text, "\n\nhi")
    assert Runtime.sessions(rt)["m1"]["notes"] == []
  end

  test "queued notes: idle delivery is passive, a busy manager gets them when the turn settles, capped at 40", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("m1", %{"role" => "manager", "name" => "mgr", "spawn" => nil}))
    Runtime.handle(rt, spawn_cmd("s1", %{"name" => "w1", "spawn" => nil}))
    assert_receive {:start, _}
    assert_receive {:start, _}
    Process.sleep(20)
    # idle now: handed over at once as a passive message (no turn)
    Runtime.handle(rt, %{
      "op" => "ledger",
      "node" => "s1",
      "topic" => "t1",
      "args" => %{"op" => "append", "entry" => %{"id" => "L1", "type" => "decision", "text" => "use v2"}}
    })

    assert_receive {:fake, {:request, "m1", %{req: "send_message", no_reply: true, content: t1}}}, 15_000
    assert t1 =~ "use v2"
    # no turn-starting copy of the note. (A late batch from an earlier test's runtime can land in
    # this mailbox on a loaded machine: the fake session routes through one global pid.)
    {:messages, mb} = Process.info(self(), :messages)

    refute Enum.any?(mb, fn
             {:fake, {:send_message, "m1", text}} -> text =~ "use v2"
             _ -> false
           end)

    assert Runtime.sessions(rt)["m1"]["notes"] == []
    # busy: queued, capped, then delivered at turn end
    Runtime.turn_started(rt, "m1")

    for i <- 1..45,
        do:
          Runtime.handle(rt, %{
            "op" => "ledger",
            "node" => "s1",
            "topic" => "t1",
            "args" => %{"op" => "append", "entry" => %{"id" => "L#{i + 1}", "type" => "decision", "text" => "n#{i}"}}
          })

    notes = Runtime.sessions(rt)["m1"]["notes"]
    assert length(notes) == 40 and List.last(notes)["text"] =~ "n45" and hd(notes)["text"] =~ "n6"
    refute_received {:fake, {:request, "m1", %{req: "send_message"}}}
    Runtime.turn_ended(rt, "m1")
    assert_receive {:fake, {:request, "m1", %{req: "send_message", content: t2}}}, 15_000
    assert t2 =~ "n45" and not (t2 =~ "] n5\n")
    assert Runtime.sessions(rt)["m1"]["notes"] == []
  end

  test "queued notes ride along with a watch wake of a busy manager", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("m1", %{"role" => "manager", "name" => "mgr", "spawn" => nil}))
    Runtime.handle(rt, spawn_cmd("s1", %{"name" => "w1", "spawn" => nil}))
    assert_receive {:start, _}
    assert_receive {:start, _}
    Process.sleep(20)
    Runtime.turn_started(rt, "m1")

    Runtime.handle(rt, %{
      "op" => "ledger",
      "node" => "s1",
      "topic" => "t1",
      "args" => %{"op" => "append", "entry" => %{"id" => "L1", "type" => "decision", "text" => "use v2"}}
    })

    assert [_] = Runtime.sessions(rt)["m1"]["notes"]
    assert :delivered = Router.call(rt, {:sid, "m1"}, {:host_wake, "m1", "watch fired"})
    assert_receive {:fake, {:send_message, "m1", text}}, 15_000
    assert text =~ "use v2" and String.ends_with?(text, "\n\nwatch fired")
    assert Runtime.sessions(rt)["m1"]["notes"] == []
  end

  test "B185: a host wake that reaches the edge after its caller's deadline is not applied", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("m1", %{"role" => "manager", "name" => "mgr", "spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(20)
    Runtime.turn_started(rt, "m1")
    late = System.monotonic_time(:millisecond) - 1
    assert :pending_resume = Router.call(rt, {:sid, "m1"}, {:host_wake, "m1", "too late", late})
    refute_receive {:fake, {:send_message, "m1", _}}, 300
    soon = System.monotonic_time(:millisecond) + 60_000
    assert :delivered = Router.call(rt, {:sid, "m1"}, {:host_wake, "m1", "in time", soon})
    assert_receive {:fake, {:send_message, "m1", text}}, 15_000
    assert text =~ "in time"
  end

  test "B188: the node tick sees autonomy changed after its first tick", c do
    {_, rt} = start(c)
    inst = Router.inst(rt)
    Runtime.tick(rt)
    refute Map.has_key?(:sys.get_state(Polianka.Edge.Node.Tick.name(inst)).st.autonomy["topics"] || %{}, "t188")
    Polianka.Edge.Node.Env.put_autonomy(inst, "t188", %{"level" => "full"})
    Runtime.tick(rt)
    assert %{"t188" => "full"} = :sys.get_state(Polianka.Edge.Node.Tick.name(inst)).st.autonomy["topics"]
  end

  test "B185: the default cwd of a watch is not the home folder when the edge is busy" do
    me = self()

    {:ok, busy} =
      Task.start_link(fn ->
        {:ok, _} = Registry.register(Polianka.Registry, {:edge_rt_sid, "b185"}, nil)
        send(me, :registered)

        receive do
          :stop -> :ok
        end
      end)

    assert_receive :registered
    assert_raise ArgumentError, ~r/busy/, fn -> HostDeps.cwd_of("b185") end
    send(busy, :stop)
  end

  test "c11 wait_session: the host's watch cfg reads a session's state from its runtime row", c do
    {_, rt} = start(c)
    cfg = HostDeps.watches(%{topic: "t1"})
    assert is_function(cfg.session_status, 2)
    assert Map.has_key?(cfg, :records_store)

    Runtime.handle(rt, spawn_cmd("ws1"))
    assert_receive {:fake, {:send_message, "ws1", _}}
    # the spawned session reports its runtime status as is (starting until its first turn settles)
    assert {:ok, %{"state" => state}} = cfg.session_status.("ws1", "other")
    assert state in ["starting", "live"]

    assert %{"status" => "killed"} = Runtime.handle(rt, %{"op" => "kill", "node" => "ws1"})
    # the wait_session template's done_when matches what the watch prints for it
    assert {:ok, %{"state" => "ended"}} = cfg.session_status.("ws1", "other")
    assert {:error, _} = cfg.session_status.("no-such-session", "other")
    assert HostDeps.status_state(%{"status" => "paused", "status_reason" => "settled"}) == "done"
    assert HostDeps.status_state(%{"status" => "completed"}) == "done"
  end

  test "reopen_session restarts a completed session and delivers the text (R40)", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}
    Process.sleep(20)
    assert %{"status" => "completed"} = Runtime.handle(rt, %{"op" => "complete_session", "node" => "s1"})
    assert_receive {:stop, "s1"}

    assert %{"reopened" => true} =
             Runtime.handle(rt, %{"op" => "reopen_session", "node" => "s1", "args" => %{"text" => "go on"}})

    assert_receive {:pub, "s1", "t1", %{"type" => "session.reopened", "payload" => %{"with_message" => true}}}
    assert_receive {:start, o}
    assert o[:id] == "s1"
    assert_receive {:fake, {:send_message, "s1", "go on"}}, 15_000
    assert %{"dup" => true} = Runtime.handle(rt, %{"op" => "reopen_session", "node" => "s1"})
    assert %{"accepted" => false} = Runtime.handle(rt, %{"op" => "reopen_session", "node" => "zz"})
  end

  test "auto_add widens writes visibly, nil when covered (G24)", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil, "access" => %{"write" => ["src"]}}))
    assert_receive {:start, _}
    Process.sleep(20)
    assert Runtime.auto_add(rt, "s1", "specs/x.md", "spec draft x") =~ "Added specs/x.md to your writes (spec draft x)"

    assert_receive {:pub, "s1", "t1",
                    %{
                      "type" => "session.access_changed",
                      "payload" => %{"via" => "auto_add", "access" => %{"write" => w}}
                    }}

    assert "specs/x.md" in w
    assert Runtime.auto_add(rt, "s1", "specs/x.md", "again") == nil
    assert Runtime.auto_add(rt, "zz", "a", "b") == nil
  end

  test "core-driven kill/complete are quiet (core already recorded them)", c do
    {_, rt} = start(c)
    for s <- ~w(s1 s2), do: Runtime.handle(rt, spawn_cmd(s, %{"spawn" => nil}))
    assert_receive {:start, _}
    assert_receive {:start, _}
    Process.sleep(20)
    assert %{"status" => "killed"} = Runtime.handle(rt, %{"op" => "kill", "session" => "s1", "quiet" => true})
    assert_receive {:stop, "s1"}

    assert %{"status" => "completed"} =
             Runtime.handle(rt, %{"op" => "complete_session", "session" => "s2", "quiet" => true})

    assert_receive {:stop, "s2"}
    refute_receive {:pub, _, _, %{"type" => "session.stopped"}}, 100
    refute_received {:pub, _, _, %{"type" => "session.completed"}}
  end

  test "write_files writes relative files under an absolute root and refuses escapes", c do
    {_, rt} = start(c)
    dir = Path.join(c.root, "proj")

    assert %{"accepted" => true} =
             Runtime.handle(rt, %{
               "op" => "write_files",
               "root" => dir,
               "files" => [%{"path" => "dev/suggestions/pr_1.md", "text" => "# hi\n"}]
             })

    assert File.read!(Path.join(dir, "dev/suggestions/pr_1.md")) == "# hi\n"

    assert %{"accepted" => false} =
             Runtime.handle(rt, %{
               "op" => "write_files",
               "root" => dir,
               "files" => [%{"path" => "../x", "text" => "no"}]
             })

    refute File.exists?(Path.join(c.root, "x"))
    assert %{"accepted" => false} = Runtime.handle(rt, %{"op" => "write_files", "root" => "rel", "files" => []})
  end

  test "registry is durable and live sessions are reattached at boot", c do
    {pid, rt} = start(c, boot: false)
    for s <- ~w(s1 s2 s3), do: Runtime.handle(rt, spawn_cmd(s, %{"spawn" => nil}))
    for _ <- 1..3, do: assert_receive({:start, _})
    Process.sleep(20)
    flush_fake()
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

  describe "synchronous model rpcs (jcode answers)" do
    setup c do
      routes = [
        %{"provider" => "Claude", "model" => "claude-opus-4-7", "available" => true},
        %{"provider" => "OpenAI", "model" => "gpt-5.5", "available" => false, "detail" => "no OpenAI login"}
      ]

      :persistent_term.put({CallSession, :routes}, routes)

      :persistent_term.put({CallSession, :reply}, fn
        %{req: "list_models"} ->
          {:ok, %{"ev" => "models", "models" => ["claude-opus-4-7", "gpt-5.5"]}}

        %{req: "get_runtime_info"} ->
          {:ok, %{"ev" => "runtime_info", "routes" => :persistent_term.get({CallSession, :routes})}}

        %{req: "set_reasoning_effort", effort: "minimal"} ->
          {:error, "invalid_request: minimal is not supported by claude\nmore"}

        %{req: "set_reasoning_effort", effort: "xhigh"} ->
          {:error, "invalid_request: xhigh is not supported"}

        %{req: "set_model", model: "claude:slow"} ->
          {:error, :timeout}

        %{req: "set_reasoning_effort", effort: "max"} ->
          {:error, :timeout}

        _ ->
          {:ok, %{"ev" => "ok"}}
      end)

      Application.put_env(:polianka, :auth_refresh_ms, 50)
      on_exit(fn -> Application.delete_env(:polianka, :auth_refresh_ms) end)
      {_, rt} = start(c, session: CallSession)
      Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
      assert_receive {:start, _}
      {:ok, rt: rt}
    end

    test "get_available_models answers jcode's live catalog", %{rt: rt} do
      assert %{
               "models" => [
                 %{
                   "provider" => "anthropic",
                   "id" => "claude-opus-4-7",
                   "name" => "claude-opus-4-7",
                   "reasoning" => true
                 }
               ]
             } =
               Runtime.handle(rt, %{"op" => "rpc", "session" => "s1", "rpc" => %{"type" => "get_available_models"}})

      assert_receive {:call, "s1", %{req: "list_models"}}
    end

    test "thinking: off is none, minimal falls back to low, a refusal is an error", %{rt: rt} do
      th = fn l ->
        Runtime.handle(rt, %{"op" => "rpc", "session" => "s1", "rpc" => %{"type" => "set_thinking_level", "level" => l}})
      end

      assert %{"accepted" => true, "level" => "off"} = th.("off")
      assert_receive {:call, "s1", %{req: "set_reasoning_effort", effort: "none"}}
      assert %{"accepted" => true, "level" => "low"} = th.("minimal")
      assert_receive {:call, "s1", %{req: "set_reasoning_effort", effort: "low"}}

      assert %{
               "accepted" => false,
               "refused" => "xhigh is not supported",
               "error" => "thinking not applied: xhigh is not supported"
             } = th.("xhigh")
    end

    test "a planned effort jcode refuses is shown on the session row", %{rt: rt} do
      Runtime.handle(rt, spawn_cmd("xr1", %{"spawn" => nil, "thinking" => "xhigh"}))

      assert_receive {:pub, "xr1", "t1",
                      %{"type" => "session.status", "payload" => %{"status_detail" => "effort not set: " <> why}}},
                     15_000

      assert why =~ "xhigh not applied"
    end

    test "set_model checks the login first, sends a qualified spec, reports the level", %{rt: rt} do
      assert %{"accepted" => false, "error" => err} =
               Runtime.handle(rt, %{"op" => "set_model", "node" => "s1", "provider" => "openai", "modelId" => "gpt-5.5"})

      assert err =~ "gpt-5.5 is not available on openai: no OpenAI login" and err =~ "jcode login --provider openai"
      assert_receive {:call, "s1", %{req: "notify_auth_changed", provider: "openai", session_id: nil}}
      refute_received {:call, "s1", %{req: "set_model", model: "openai" <> _}}

      assert %{"accepted" => true, "model" => "anthropic/claude-opus-4-7", "level" => "high"} =
               Runtime.handle(rt, %{
                 "op" => "set_model",
                 "node" => "s1",
                 "provider" => "anthropic",
                 "modelId" => "claude-opus-4-7",
                 "level" => "high"
               })

      assert_receive {:call, "s1", %{req: "set_model", model: "claude:claude-opus-4-7"}}

      # jcode reports the model and level it applied; the stored row follows that report (a pick writes nothing)
      Polianka.Edge.Runtime.HostDeps.adopt("s1", %{"model" => "anthropic/claude-opus-4-7", "thinking" => "high"})

      # a login that landed after the session started: auth reload makes it available
      :persistent_term.put({CallSession, :routes}, [
        %{"provider" => "openai", "model" => "gpt-5.5", "available" => true}
      ])

      assert %{"accepted" => true, "model" => "openai/gpt-5.5"} =
               Runtime.handle(rt, %{
                 "op" => "rpc",
                 "session" => "s1",
                 "rpc" => %{"type" => "set_model", "model" => "openai/gpt-5.5"}
               })

      # busy session: no answer in time means it applies before the next request
      assert %{"accepted" => true, "queued" => true, "applies" => "next_request"} =
               Runtime.handle(rt, %{"op" => "set_model", "node" => "s1", "model" => "claude:slow"})
    end

    test "a busy session answers a model + thinking switch fast, queued for its next request", %{rt: rt} do
      # jcode answers a switch only when it applies it (its next provider request): the hub must not wait
      # seconds for that, two waits in a row went past the hub's 5 s edge limit and showed a failure
      assert Runtime.switch_reply_ms() <= 1_000

      assert %{"accepted" => true, "queued" => true, "applies" => "next_request", "level" => "max"} =
               Runtime.handle(rt, %{"op" => "set_model", "node" => "s1", "model" => "claude:slow", "level" => "max"})

      assert_receive {:call, "s1", %{req: "set_reasoning_effort", effort: "max"}}
    end

    test "a short model name (sonnet) is resolved against the live catalog, never sent to jcode raw", %{rt: rt} do
      :persistent_term.put({CallSession, :routes}, [
        %{"provider" => "Claude", "model" => "claude-opus-5-5", "available" => true},
        %{"provider" => "Claude", "model" => "claude-sonnet-4-6", "available" => true},
        %{"provider" => "Claude", "model" => "claude-sonnet-5-5", "available" => true}
      ])

      base = :persistent_term.get({CallSession, :reply})

      :persistent_term.put({CallSession, :reply}, fn
        %{req: "list_models"} ->
          {:ok, %{"ev" => "models", "models" => ["claude-opus-5-5", "claude-sonnet-4-6", "claude-sonnet-5-5"]}}

        b ->
          base.(b)
      end)

      assert %{"accepted" => true, "model" => "anthropic/claude-sonnet-5-5", "level" => "high"} =
               Runtime.handle(rt, %{
                 "op" => "rpc",
                 "session" => "s1",
                 "rpc" => %{"type" => "set_model", "model" => "sonnet", "level" => "high"}
               })

      assert_receive {:call, "s1", %{req: "set_model", model: "claude:claude-sonnet-5-5"}}
      refute_received {:call, "s1", %{req: "set_model", model: "sonnet"}}
    end

    test "an unknown model is refused with the valid list, and nothing is sent to jcode", %{rt: rt} do
      # the setup spawn's own default set_model (haiku) arrives first; only what follows is checked
      assert_receive {:call, "s1", %{req: "set_model", model: "claude:claude-haiku-5-5"}}, 15_000

      assert %{"accepted" => false, "error" => err} =
               Runtime.handle(rt, %{
                 "op" => "rpc",
                 "session" => "s1",
                 "rpc" => %{"type" => "set_model", "model" => "nonesuch-model"}
               })

      assert err =~ ~s(unknown model "nonesuch-model") and err =~ "valid: "
      refute_received {:call, "s1", %{req: "set_model"}}
    end

    test "a spawn whose stored model jcode does not list starts with a note, never the default", %{rt: rt} do
      Runtime.handle(rt, spawn_cmd("un1", %{"model" => "nonesuch-model"}))

      assert_receive {:pub, "un1", "t1",
                      %{"type" => "session.status", "payload" => %{"status_detail" => "model not set: " <> why}}},
                     15_000

      assert why =~ ~s(unknown model "nonesuch-model")
      refute_received {:call, "un1", %{req: "set_model"}}
    end

    test "a spawn given the short name sonnet starts on the catalog's newest sonnet", %{rt: rt} do
      :persistent_term.put({CallSession, :routes}, [
        %{"provider" => "Claude", "model" => "claude-opus-5-5", "available" => true},
        %{"provider" => "Claude", "model" => "claude-sonnet-5-5", "available" => true}
      ])

      base = :persistent_term.get({CallSession, :reply})

      :persistent_term.put({CallSession, :reply}, fn
        %{req: "list_models"} -> {:ok, %{"ev" => "models", "models" => ["claude-opus-5-5", "claude-sonnet-5-5"]}}
        b -> base.(b)
      end)

      Runtime.handle(rt, spawn_cmd("sn1", %{"model" => "sonnet", "thinking" => "high"}))
      assert_receive {:call, "sn1", %{req: "set_model", model: "claude:claude-sonnet-5-5"}}, 15_000
      assert_receive {:call, "sn1", %{req: "set_reasoning_effort", effort: "high"}}, 15_000
      refute_received {:call, "sn1", %{req: "set_model", model: "sonnet"}}
    end

    test "a switch on a session still connecting waits for it instead of reporting not applied", %{rt: rt} do
      cnt = :counters.new(1, [])
      Application.put_env(:polianka, :restore_model_poll_ms, 10)
      on_exit(fn -> Application.delete_env(:polianka, :restore_model_poll_ms) end)
      base = :persistent_term.get({CallSession, :reply})

      :persistent_term.put({CallSession, :reply}, fn
        %{req: "set_model", model: "claude:claude-sonnet-5-5"} = b ->
          :counters.add(cnt, 1, 1)
          if :counters.get(cnt, 1) <= 3, do: {:error, {:not_connected, :connecting}}, else: base.(b)

        b ->
          base.(b)
      end)

      assert %{"accepted" => true, "model" => "anthropic/claude-sonnet-5-5"} =
               Runtime.handle(rt, %{
                 "op" => "set_model",
                 "node" => "s1",
                 "provider" => "anthropic",
                 "modelId" => "claude-sonnet-5-5",
                 "level" => "high"
               })

      assert :counters.get(cnt, 1) == 4
      assert_receive {:call, "s1", %{req: "set_reasoning_effort", effort: "high"}}
    end

    test "a switch sent while the session is connecting shows queued, then is sent once it connects", %{rt: rt} do
      up = :counters.new(1, [])
      Application.put_env(:polianka, :restore_model_poll_ms, 10)
      on_exit(fn -> Application.delete_env(:polianka, :restore_model_poll_ms) end)
      base = :persistent_term.get({CallSession, :reply})

      :persistent_term.put({CallSession, :reply}, fn b ->
        if :counters.get(up, 1) == 1 or b[:req] not in ["set_model", "get_runtime_info", "list_models"],
          do: base.(b),
          else: {:error, {:not_connected, :connecting}}
      end)

      assert %{"accepted" => true, "queued" => true, "connecting" => true} =
               Runtime.handle(rt, %{
                 "op" => "set_model",
                 "node" => "s1",
                 "provider" => "anthropic",
                 "modelId" => "claude-sonnet-5-5",
                 "level" => "high"
               })

      assert_receive {:pub, "s1", "t1",
                      %{"type" => "session.status", "payload" => %{"status_detail" => "model queued" <> _}}},
                     5_000

      :counters.put(up, 1, 1)
      assert_receive {:call, "s1", %{req: "set_model", model: "claude:claude-sonnet-5-5"}}, 15_000
      assert_receive {:call, "s1", %{req: "set_reasoning_effort", effort: "high"}}, 15_000
    end

    # effort-probe 2026-12-04: a pick reached jcode, then the spawn's restore sent its stale opus high 50 ms later
    test "a pick made while a spawn is still connecting is what jcode runs, the spawn's model never follows it", %{
      rt: rt
    } do
      up = :counters.new(1, [])
      me = self()
      Application.put_env(:polianka, :restore_model_poll_ms, 10)
      on_exit(fn -> Application.delete_env(:polianka, :restore_model_poll_ms) end)

      :persistent_term.put({CallSession, :routes}, [
        %{"provider" => "Claude", "model" => "claude-opus-5-5", "available" => true},
        %{"provider" => "Claude", "model" => "claude-sonnet-5-5", "available" => true}
      ])

      base = :persistent_term.get({CallSession, :reply})

      :persistent_term.put({CallSession, :reply}, fn b ->
        cond do
          :counters.get(up, 1) == 0 ->
            {:error, {:not_connected, :connecting}}

          b[:req] == "list_models" ->
            {:ok, %{"ev" => "models", "models" => ["claude-opus-5-5", "claude-sonnet-5-5"]}}

          true ->
            if b[:req] in ["set_model", "set_reasoning_effort"], do: send(me, {:sent, b})
            base.(b)
        end
      end)

      Runtime.handle(rt, spawn_cmd("p1", %{"model" => "claude-opus-5-5", "thinking" => "high"}))

      assert %{"accepted" => true, "connecting" => true} =
               Runtime.handle(rt, %{
                 "op" => "set_model",
                 "node" => "p1",
                 "provider" => "anthropic",
                 "modelId" => "claude-sonnet-5-5",
                 "level" => "medium"
               })

      Process.sleep(100)
      :counters.put(up, 1, 1)

      assert_receive {:sent, %{req: "set_model", model: first}}, 15_000
      assert first == "claude:claude-sonnet-5-5"
      assert_receive {:sent, %{req: "set_reasoning_effort", effort: "medium"}}, 15_000
      # the restore has run out by now (each attempt polls every 10 ms)
      Process.sleep(500)
      refute_received {:sent, %{req: "set_model", model: "claude:claude-opus-5-5"}}
      refute_received {:sent, %{req: "set_reasoning_effort", effort: "high"}}
    end

    test "a reconnect to a jcode that restored another model and effort sends the row's pick again" do
      me = self()

      :persistent_term.put({CallSession, :routes}, [
        %{"provider" => "Claude", "model" => "claude-haiku-5-5", "available" => true},
        %{"provider" => "Claude", "model" => "claude-sonnet-5-5", "available" => true}
      ])

      # jcode came back (a reused daemon after a topic close) running its own saved haiku xhigh
      :persistent_term.put({CallSession, :reply}, fn
        %{req: "get_runtime_info"} ->
          {:ok,
           %{
             "ev" => "runtime_info",
             "provider" => "claude",
             "model" => "claude-haiku-5-5",
             "reasoning_effort" => "xhigh",
             "routes" => :persistent_term.get({CallSession, :routes})
           }}

        %{req: "list_models"} ->
          {:ok, %{"ev" => "models", "models" => ["claude-haiku-5-5", "claude-sonnet-5-5"]}}

        %{req: r} = b when r in ["set_model", "set_reasoning_effort"] ->
          send(me, {:sent, b})
          {:ok, %{"ev" => "ok"}}

        _ ->
          {:ok, %{"ev" => "ok"}}
      end)

      HostDeps.adopt("s1", %{"status" => "live", "model" => "anthropic/claude-sonnet-5-5", "thinking" => "high"})
      ref = HostDeps.connected("s1", :reused)
      assert is_reference(ref)

      # the session's prompts are held until both are sent: the release comes after the effort, never between
      seen =
        Stream.repeatedly(fn ->
          receive do
            {:sent, %{req: r}} -> r
            {:model_hold_done, ^ref} -> :done
          after
            5_000 -> :timeout
          end
        end)
        |> Enum.reduce_while([], fn m, acc ->
          if m in [:done, :timeout], do: {:halt, [m | acc]}, else: {:cont, [m | acc]}
        end)
        |> Enum.reverse()

      assert seen == ["set_model", "set_reasoning_effort", :done]
    end

    test "a reconnect to a jcode already on the row's model and effort sends nothing" do
      me = self()

      :persistent_term.put({CallSession, :reply}, fn
        %{req: "get_runtime_info"} = b ->
          send(me, {:asked, b})

          {:ok,
           %{
             "ev" => "runtime_info",
             "provider" => "anthropic",
             "model" => "claude-opus-4-7",
             "reasoning_effort" => "high"
           }}

        %{req: r} = b when r in ["set_model", "set_reasoning_effort"] ->
          send(me, {:sent, b})
          {:ok, %{"ev" => "ok"}}

        _ ->
          {:ok, %{"ev" => "ok"}}
      end)

      HostDeps.adopt("s1", %{"status" => "live", "model" => "claude/claude-opus-4-7", "thinking" => "high"})
      ref = HostDeps.connected("s1", :reused)
      assert_receive {:asked, _}, 5_000
      # nothing to set: the held prompts go at once
      assert_receive {:model_hold_done, ^ref}, 5_000
      refute_received {:sent, _}
    end

    test "a connect of a session still starting releases its prompts at once (the launch restore sets the model)" do
      HostDeps.adopt("s1", %{"status" => "starting", "model" => "claude/claude-opus-4-7", "thinking" => "high"})
      ref = HostDeps.connected("s1", :launched)
      assert_receive {:model_hold_done, ^ref}, 1_000
    end

    test "a connect of a session with no edge runtime holds nothing" do
      assert HostDeps.connected("no-such-session", :reused) == nil
    end

    test "a pick made while a reconnect check runs wins over the row the check read", %{rt: rt} do
      me = self()
      gate = :counters.new(1, [])

      :persistent_term.put({CallSession, :routes}, [
        %{"provider" => "Claude", "model" => "claude-haiku-5-5", "available" => true},
        %{"provider" => "Claude", "model" => "claude-sonnet-5-5", "available" => true},
        %{"provider" => "Claude", "model" => "claude-opus-4-7", "available" => true}
      ])

      :persistent_term.put({CallSession, :reply}, fn
        %{req: "get_runtime_info"} = b ->
          send(me, {:asked, b})
          # hold the check until the pick below is in
          for _ <- 1..200, :counters.get(gate, 1) == 0, do: Process.sleep(10)

          {:ok,
           %{
             "ev" => "runtime_info",
             "provider" => "claude",
             "model" => "claude-haiku-5-5",
             "reasoning_effort" => "xhigh",
             "routes" => :persistent_term.get({CallSession, :routes})
           }}

        %{req: "list_models"} ->
          {:ok, %{"ev" => "models", "models" => ["claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-4-7"]}}

        %{req: r} = b when r in ["set_model", "set_reasoning_effort"] ->
          send(me, {:sent, b})
          {:ok, %{"ev" => "ok"}}

        _ ->
          {:ok, %{"ev" => "ok"}}
      end)

      HostDeps.adopt("s1", %{"status" => "live", "model" => "anthropic/claude-sonnet-5-5", "thinking" => "high"})
      ref = HostDeps.connected("s1", :reused)
      assert_receive {:asked, _}, 5_000

      assert %{"accepted" => true} =
               Runtime.handle(rt, %{
                 "op" => "set_model",
                 "node" => "s1",
                 "provider" => "anthropic",
                 "modelId" => "claude-opus-4-7",
                 "level" => "medium"
               })

      assert_receive {:sent, %{req: "set_model", model: "claude:claude-opus-4-7"}}, 5_000
      :counters.put(gate, 1, 1)
      Process.sleep(500)
      refute_received {:sent, %{req: "set_model", model: "claude:claude-sonnet-5-5"}}
      refute_received {:sent, %{req: "set_reasoning_effort", effort: "high"}}
      # the check that gave way still lets the held prompts go
      assert_receive {:model_hold_done, ^ref}, 5_000
    end
  end

  describe "ops" do
    test "human prompt publishes input.received and input.delivered", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("i1"))
      assert_receive {:fake, {:send_message, "i1", _}}

      Runtime.handle(rt, %{
        "op" => "rpc",
        "session" => "i1",
        "actor" => "human",
        "via" => "web",
        "id" => "c9",
        "rpc" => %{"type" => "prompt", "message" => "hi"}
      })

      assert_receive {:pub, "i1", "t1",
                      %{"type" => "input.received", "payload" => %{"actor" => "human", "text" => "hi", "cmd" => "c9"}}}

      assert_receive {:pub, "i1", "t1", %{"type" => "input.delivered", "payload" => %{"node" => "i1", "cmd" => "c9"}}}
    end

    test "an explicit folder-topic manager spawn registers its folder as a project root, once", c do
      {_, rt} = start(c)
      dir = Path.join(c.root, "proj")
      File.mkdir_p!(dir)
      cmd = spawn_cmd("m1", %{"role" => "manager", "cwd" => dir, "explicit" => true})

      assert %{"accepted" => true} = Runtime.handle(rt, cmd)

      assert_receive {:pub, _, "t1",
                      %{"type" => "topic.settings_changed", "payload" => %{"patch" => %{"project_roots" => roots}}}}

      # roots is shared by the run's topic, so check only this folder's entry
      assert [%{"path" => ^dir, "by" => "human"}] = Enum.filter(roots, &(&1["path"] == dir))
      assert dir in Polianka.ProjectRoots.paths(%{"project_roots" => roots})

      # a second explicit spawn of the same folder adds nothing
      Runtime.handle(rt, spawn_cmd("m2", %{"role" => "manager", "cwd" => dir, "explicit" => true}))
      refute_receive {:pub, _, "t1", %{"type" => "topic.settings_changed"}}, 200
    end

    test "a folder too wide to be a root is not registered and the spawn still goes ahead", c do
      {_, rt} = start(c)
      cmd = spawn_cmd("m3", %{"role" => "manager", "cwd" => "/tmp", "explicit" => true})

      assert %{"accepted" => true} = Runtime.handle(rt, cmd)
      refute_receive {:pub, _, "t1", %{"type" => "topic.settings_changed"}}, 200
    end

    test "topic_settings, set_mode and ledger ops publish their events", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("o1"))
      assert_receive {:fake, {:send_message, "o1", _}}

      assert %{"accepted" => true} =
               Runtime.handle(rt, %{
                 "op" => "topic_settings",
                 "topic" => "t1",
                 "args" => %{"patch" => %{"auto_relaunch" => false, "bogus" => 1}}
               })

      assert_receive {:pub, _, "t1",
                      %{
                        "type" => "topic.settings_changed",
                        "payload" => %{"patch" => p, "from" => %{"auto_relaunch" => nil}}
                      }}

      assert p == %{"auto_relaunch" => false}

      assert %{"accepted" => false} =
               Runtime.handle(rt, %{"op" => "topic_settings", "topic" => "t1", "args" => %{"patch" => %{}}})

      # the legacy set_mode applies the preset's three settings; the widening to code needs confirmation
      assert %{"accepted" => false, "widens" => _} =
               Runtime.handle(rt, %{"op" => "set_mode", "session" => "o1", "args" => %{"mode" => "build"}})

      assert %{"mode" => "build"} =
               Runtime.handle(rt, %{
                 "op" => "set_mode",
                 "session" => "o1",
                 "confirm_widen" => true,
                 "args" => %{"mode" => "build"}
               })

      assert_receive {:pub, "o1", "t1", %{"type" => "session.settings_changed", "payload" => %{"setting" => "plan"}}}

      assert %{"accepted" => true} =
               Runtime.handle(rt, %{
                 "op" => "ledger",
                 "topic" => "t1",
                 "actor" => "human",
                 "args" => %{"op" => "append", "entry" => %{"text" => "use X", "type" => "decision"}}
               })

      assert_receive {:pub, _, "t1",
                      %{
                        "type" => "ledger.appended",
                        "payload" => %{"kind" => "entry", "entry" => %{"text" => "use X", "by" => %{"kind" => "human"}}}
                      }}

      Runtime.handle(rt, %{"op" => "ledger", "topic" => "t1", "args" => %{"op" => "revert", "entry" => %{"id" => "L1"}}})

      assert_receive {:pub, _, "t1",
                      %{
                        "type" => "ledger.appended",
                        "payload" => %{"kind" => "status", "status" => %{"target" => "L1", "op" => "revert"}}
                      }}
    end

    test "pause stops the daemon and publishes session.paused; resume restarts it", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("p1"))
      assert_receive {:start, _}
      assert %{"accepted" => true, "status" => "paused"} = Runtime.handle(rt, %{"op" => "pause", "session" => "p1"})
      assert_receive {:stop, "p1"}
      assert_receive {:pub, "p1", "t1", %{"type" => "session.paused"}}
      assert %{"p1" => %{"status" => "paused"}} = Runtime.sessions(rt)
      assert %{"dup" => true} = Runtime.handle(rt, %{"op" => "pause", "session" => "p1"})
    end

    test "pause_all pauses the topic's workers and holds it; resume undoes", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("a1"))
      Runtime.handle(rt, spawn_cmd("a2"))
      assert_receive {:fake, {:send_message, "a1", _}}
      assert_receive {:fake, {:send_message, "a2", _}}
      assert %{"affected" => ["a1", "a2"]} = Runtime.handle(rt, %{"op" => "pause_all", "topic" => "t1"})

      assert_receive {:pub, _, "t1",
                      %{"type" => "autonomy.changed", "payload" => %{"to" => "hold", "scope" => "topic"}}}

      assert %{"resumed" => r} =
               Runtime.handle(rt, %{"op" => "pause_all", "topic" => "t1", "args" => %{"resume" => true}})

      assert Enum.sort(r) == ["a1", "a2"]
    end

    test "a second pause_all keeps the first one's sessions so resume restores them all", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("a1"))
      assert_receive {:fake, {:send_message, "a1", _}}
      assert %{"affected" => ["a1"]} = Runtime.handle(rt, %{"op" => "pause_all", "topic" => "t1"})
      Runtime.handle(rt, spawn_cmd("a2"))
      assert_receive {:fake, {:send_message, "a2", _}}
      assert %{"affected" => _} = Runtime.handle(rt, %{"op" => "pause_all", "topic" => "t1"})

      assert %{"resumed" => r} =
               Runtime.handle(rt, %{"op" => "pause_all", "topic" => "t1", "args" => %{"resume" => true}})

      assert Enum.sort(r) == ["a1", "a2"]
    end

    test "R6: a watch wake to the manager is recorded in the root wake budget", c do
      {_, rt} = start(c, hosts: false)
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}, 15_000
      root = Runtime.Roots.root(rt, "t1")
      assert is_pid(root)
      assert :delivered = Router.call(rt, {:sid, "m1"}, {:host_wake, "m1", "watch fired"})
      assert_receive {:fake, {:send_message, "m1", "watch fired"}}, 15_000
      # the wake is recorded by a cast to the root: poll instead of reading its state once
      wakes =
        Enum.reduce_while(1..80, [], fn _, _ ->
          case :sys.get_state(root).wakes do
            [_ | _] = w ->
              {:halt, w}

            w ->
              Process.sleep(25)
              {:cont, w}
          end
        end)

      assert [%{"source" => "watch", "detail" => "watch fired"}] = wakes
    end

    test "set_autonomy hold parks host deliveries until released", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("h1"))
      assert_receive {:fake, {:send_message, "h1", _card}}

      assert %{"effective" => "hold"} =
               Runtime.handle(rt, %{
                 "op" => "set_autonomy",
                 "session" => "h1",
                 "args" => %{"node" => "h1", "level" => "hold"}
               })

      # C38: the board's autonomy column rides on session.status
      assert_receive {:pub, "h1", _, %{"type" => "session.status", "payload" => %{"autonomy_effective" => "hold"}}}
      assert :delivered = Router.call(rt, {:sid, "h1"}, {:host_wake, "h1", "child done"})
      refute_receive {:fake, {:send_message, "h1", "child done"}}, 100
      Runtime.handle(rt, %{"op" => "set_autonomy", "session" => "h1", "args" => %{"node" => "h1", "level" => nil}})
      assert_receive {:fake, {:send_message, "h1", "child done"}}

      assert %{"accepted" => false} =
               Runtime.handle(rt, %{"op" => "set_autonomy", "args" => %{"node" => "h1", "level" => "x"}})
    end

    test "G5 a held delivery is flushed with a command id", c do
      {_, rt} = start(c, session: IdSession)
      Runtime.handle(rt, spawn_cmd("h5"))
      Runtime.handle(rt, %{"op" => "set_autonomy", "session" => "h5", "args" => %{"node" => "h5", "level" => "hold"}})
      assert :delivered = Router.call(rt, {:sid, "h5"}, {:host_wake, "h5", "child done"})
      Runtime.handle(rt, %{"op" => "set_autonomy", "session" => "h5", "args" => %{"node" => "h5", "level" => nil}})
      assert_receive {:fake3, "h5", "child done", opts}
      assert is_binary(opts[:cmd_id])
    end

    test "G8 a plain agent message command publishes input.delivered with its cmd_id", c do
      {_, rt} = start(c, session: IdSession)
      Runtime.handle(rt, spawn_cmd("h8"))

      Runtime.handle(rt, %{
        "op" => "rpc",
        "session" => "h8",
        "actor" => "agent",
        "cmd_id" => "msg:k8",
        "rpc" => %{"type" => "steer", "message" => "hello"}
      })

      assert_receive {:pub, "h8", "t1", %{"type" => "input.delivered", "payload" => %{"cmd_id" => "msg:k8"}}}, 15_000
    end

    test "human abort while working sets stopped_by; human prompt clears it and flushes", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("x1"))
      assert_receive {:fake, {:send_message, "x1", _}}
      Runtime.handle(rt, %{"op" => "rpc", "session" => "x1", "actor" => "human", "rpc" => %{"type" => "abort"}})

      assert_receive {:pub, "x1", "t1",
                      %{"type" => "control.applied", "payload" => %{"stopped_by" => %{"by" => "lili"}}}}

      assert %{"x1" => %{"stopped_by" => %{"by" => "lili"}}} = Runtime.sessions(rt)
      Router.call(rt, {:sid, "x1"}, {:host_wake, "x1", "agent note"})
      refute_receive {:fake, {:send_message, "x1", "agent note"}}, 100

      Runtime.handle(rt, %{
        "op" => "rpc",
        "session" => "x1",
        "actor" => "human",
        "rpc" => %{"type" => "prompt", "message" => "go on"}
      })

      assert_receive {:fake, {:send_message, "x1", "agent note"}}
      assert %{"x1" => %{"stopped_by" => nil}} = Runtime.sessions(rt)
    end

    test "compact is a jcode request", _c do
      assert [{:request, %{req: "compact"}}] = Runtime.rpc_requests(%{"type" => "compact"})
    end

    test "get_state, get_session_stats, get_messages and clear_queue answer from the session" do
      info = fn -> %{status: :working, model: "m", follow_ups: [1, 2], turns: 3, cost: 0.5} end
      ctx = %{sid: "s", info: info, clear: fn -> {:ok, 2} end}

      req = fn
        %{req: "get_history"} -> {:ok, %{"messages" => [%{"role" => "user"}]}}
        %{req: "cancel_soft_interrupts"} -> {:ok, %{}}
      end

      assert %{"isStreaming" => true, "pendingMessageCount" => 2, "messageCount" => 3, "sessionId" => "s"} =
               Runtime.sync_rpc_result(%{"type" => "get_state"}, req, ctx)

      assert %{"cost" => 0.5} = Runtime.sync_rpc_result(%{"type" => "get_session_stats"}, req, ctx)
      assert %{"messages" => [_]} = Runtime.sync_rpc_result(%{"type" => "get_messages"}, req, ctx)
      assert %{"cleared" => 2} = Runtime.sync_rpc_result(%{"type" => "clear_queue"}, req, ctx)
    end

    test "review_result delivers the review to a live owner only", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("rv1"))
      assert_receive {:fake, {:send_message, "rv1", _card}}

      assert %{"accepted" => true, "delivered" => true, "result" => "r1", "fact" => "f"} =
               Runtime.handle(rt, %{
                 "op" => "review_result",
                 "args" => %{"result" => "r1", "fact" => "f", "owner" => "rv1", "deliver" => "accepted: good"}
               })

      assert_receive {:fake, {:send_message, "rv1", "accepted: good"}}

      assert %{"delivered" => false} =
               Runtime.handle(rt, %{
                 "op" => "review_result",
                 "args" => %{"result" => "r1", "owner" => "nobody", "deliver" => "x"}
               })

      assert %{"delivered" => false} =
               Runtime.handle(rt, %{"op" => "review_result", "args" => %{"result" => "r1", "owner" => "rv1"}})

      refute_receive {:fake, {:send_message, _, _}}, 50
    end

    test "delegate prompts the topic manager with a delegate card", c do
      {_, rt} = start(c)
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}

      assert %{"accepted" => true, "session" => "m1"} =
               Runtime.handle(rt, %{
                 "op" => "delegate",
                 "topic" => "t1",
                 "args" => %{"task" => "fix the bug", "mode" => "build", "name" => "fixer"}
               })

      assert_receive {:fake, {:send_message, "m1", text}}

      assert text =~ "[polianka delegate]" and text =~ "> fix the bug" and text =~ ~s(pace:"solo") and
               text =~ ~s(name:"fixer")

      assert %{"error" => _} = Runtime.handle(rt, %{"op" => "delegate", "topic" => "t1", "args" => %{"task" => ""}})
    end

    test "set_access on a live worker persists and restarts at the turn boundary", c do
      {_, rt} = start(c, restart_poll_ms: 10, session: Polianka.Edge.RuntimeTest.CallSession)
      Runtime.handle(rt, spawn_cmd("ac1"))
      assert_receive {:start, _}
      # a launch still in flight (set_model / set_reasoning_effort calls) is not at a turn boundary yet
      wait_status(rt, "ac1", "live", 300)
      acc = %{"net" => true}

      assert %{"applies" => "next_turn"} =
               Runtime.handle(rt, %{"op" => "set_access", "args" => %{"node" => "ac1", "access" => acc}})

      assert_receive {:pub, "ac1", "t1", %{"type" => "session.access_changed"}}
      # the session learns the relaunch is intended before it is stopped: its cut turn resumes, never "failed"
      assert_receive {:fake, {:note_relaunch, "ac1", "the access granted to you"}}, 15_000
      assert_receive {:stop, "ac1"}, 15_000
      assert_receive {:start, o}, 15_000
      assert o[:id] == "ac1"
      assert_receive {:pub, "ac1", "t1", %{"type" => "sandbox.changed"}}, 15_000
    end

    test "root :extra hooks: pre_approval mints a one-use grant, audit worktree moves the patch (G32)" do
      me = self()

      Application.put_env(:polianka, :test_pre_approval_grant, fn a ->
        send(me, {:grant, a})
        {:ok, "g1"}
      end)

      Application.put_env(:polianka, :test_audit_mover, fn repo, patch, owner ->
        send(me, {:move, repo, patch, owner})
        {:ok, "audit-1"}
      end)

      on_exit(fn ->
        Application.delete_env(:polianka, :test_pre_approval_grant)
        Application.delete_env(:polianka, :test_audit_mover)
      end)

      ask = %{
        "id" => "a1",
        "session" => "w1",
        "irreversible_class" => "publish",
        "action" => %{"tool" => "bash", "input" => %{"command" => "git push origin x"}}
      }

      assert "Pre-approved" <> _ = Runtime.root_extra("t1", "/r", :pre_approval, ask, %{"option" => "approve"})

      assert_receive {:grant,
                      %{"cls" => "publish", "pattern" => "git push origin x", "max_uses" => 1, "session" => "w1"}}

      assert nil == Runtime.root_extra("t1", "/r", :pre_approval, ask, %{"option" => "reject"})
      refute_receive {:grant, _}, 50
      aud = %{"audit" => %{"patch" => "dev/guards/p.patch", "paths" => ["a"], "suspects" => ["w1"]}}
      assert "audit-1" == Runtime.root_extra("t1", "/r", :audit, aud, %{"option" => "worktree"})
      assert_receive {:move, "/r", "dev/guards/p.patch", "w1"}
      assert nil == Runtime.root_extra("t1", "/r", :audit, aud, %{"option" => "keep"})
    end

    test "a dead or errored manager is relaunched with backoff, gives up on budget, Relaunch restarts it (B29/R11/R39)",
         c do
      :persistent_term.put({FakeSession, :status}, :errored)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      {_, rt} = start(c, root_watch_ms: 20, mgr_backoff_ms: [30])
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      assert_receive {:stop, "m1"}, 15_000
      assert_receive {:start, o}, 15_000
      assert o[:id] == "m1"

      assert_receive {:pub, "m1", "t1",
                      %{"type" => "topic.relaunched", "payload" => %{"by" => "auto", "why" => "errored"}}}

      # second relaunch after the backoff, then the budget is spent: errored status (the sidebar's fail dot)
      assert_receive {:pub, "m1", "t1", %{"type" => "topic.relaunched", "payload" => %{"by" => "auto"}}}, 15_000

      assert_receive {:pub, "m1", "t1",
                      %{
                        "type" => "session.status",
                        "payload" => %{"status" => "errored", "status_detail" => "root relaunch gave up" <> _}
                      }},
                     15_000

      refute_receive {:pub, "m1", "t1", %{"type" => "topic.relaunched"}}, 150
      :persistent_term.put({FakeSession, :status}, :idle)
      assert %{"accepted" => true, "applies" => "now"} = Runtime.handle(rt, %{"op" => "relaunch_root", "topic" => "t1"})
      assert_receive {:pub, "m1", "t1", %{"type" => "topic.relaunched", "payload" => %{"by" => "button"}}}, 15_000
      assert %{"accepted" => false} = Runtime.handle(rt, %{"op" => "relaunch_root", "topic" => "nope"})
    end

    test "B63/B68: a deploy's restart_root relaunches a manager running bg tasks once, after they end", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      :persistent_term.put({FakeSession, :bg}, ["bg1"])

      on_exit(fn ->
        :persistent_term.erase({FakeSession, :status})
        :persistent_term.erase({FakeSession, :bg})
      end)

      {_, rt} = start(c, restart_poll_ms: 10)
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      # the action's restart_root dep (HostDeps.restart_root) casts this; the manager's bg task keeps it busy
      Router.cast(rt, {:sid, "m1"}, {:host_relaunch_root, "m1", "action deploy"})

      assert_receive {:pub, "m1", "t1",
                      %{
                        "type" => "topic.relaunched",
                        "payload" => %{"by" => "action", "why" => "action deploy", "applies" => "after_turn"}
                      }},
                     15_000

      Router.cast(rt, {:sid, "m1"}, {:host_relaunch_root, "m1", "action deploy"})
      refute_receive {:stop, "m1"}, 150
      refute_receive {:pub, "m1", "t1", %{"type" => "topic.relaunched"}}, 10
      # the bg task ends: the manager restarts once (stop + start with its saved state)
      :persistent_term.put({FakeSession, :bg}, [])
      assert_receive {:stop, "m1"}, 15_000
      assert_receive {:start, o}, 15_000
      assert o[:id] == "m1"
      refute_receive {:stop, "m1"}, 150
    end

    test "a deploy's restart_root replaces the manager's daemon when it runs an old jcode binary", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()

      {_, rt} =
        start(c,
          stale_bin?: fn run, _bin ->
            send(me, {:stale?, run})
            true
          end,
          reap: &send(me, {:reap, &1})
        )

      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      Router.cast(rt, {:sid, "m1"}, {:host_relaunch_root, "m1", "action deploy"})
      assert_receive {:stop, "m1"}, 15_000
      assert_receive {:reap, run}, 15_000
      assert_receive {:start, o}, 15_000
      assert o[:run] == run
    end

    test "a relaunch keeps a manager's daemon that already runs the configured binary", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      {_, rt} = start(c, stale_bin?: fn _, _ -> false end, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      Router.cast(rt, {:sid, "m1"}, {:host_relaunch_root, "m1", "action deploy"})
      assert_receive {:start, _}, 15_000
      refute_receive {:reap, _}, 100
    end

    # relaunch_stale: two jcode builds (old, new), a current link to the new one, and the run's bridge.bin
    # recording the old build id, as a daemon launched from the old build leaves it
    defp stale_fixture(c) do
      old = Path.join([c.root, "versions", "old", "jcode"])
      new = Path.join([c.root, "versions", "new", "jcode"])
      cur = Path.join([c.root, "bin", "jcode"])
      Enum.each([old, new, cur], &File.mkdir_p!(Path.dirname(&1)))
      File.write!(old, "old build")
      File.write!(new, "new build")
      File.ln_s!(new, cur)
      run = Path.join(c.root, "run")
      File.mkdir_p!(run)
      File.write!(Path.join(run, "bridge.bin"), Polianka.Jcode.Daemon.bin_id(old))
      %{old: old, new: new, cur: cur, run: run}
    end

    # the build probe runs on the root tick (root_watch_ms: 0 leaves the timer off; the test sends the tick)
    defp probe(rt) do
      Runtime.tick(rt)
      poll_until(fn -> Runtime.handle(rt, %{"op" => "relaunch_stale"}) end, &match?(%{"probed" => true}, &1))
    end

    test "relaunch_stale dry run lists a stale session and changes nothing", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      probe(rt)

      assert %{"accepted" => true, "dry_run" => true, "current" => "new", "sessions" => [row]} =
               Runtime.handle(rt, %{"op" => "relaunch_stale"})

      assert %{"session" => "m1", "state" => "stale", "action" => "would_restart"} = row
      refute_receive {:stop, _}, 100
      refute_receive {:reap, _}, 10
      assert File.read!(Path.join(f.run, "bridge.bin")) == Polianka.Jcode.Daemon.bin_id(f.old)
    end

    test "relaunch_stale before any probe starts one itself and answers probed after a moment", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10)
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      # no :root_watch tick is sent: the first ask is what starts the probe
      assert %{"accepted" => true, "probed" => false} = Runtime.handle(rt, %{"op" => "relaunch_stale"})

      assert %{"sessions" => [%{"session" => "m1", "state" => "stale"}]} =
               poll_until(fn -> Runtime.handle(rt, %{"op" => "relaunch_stale"}) end, &match?(%{"probed" => true}, &1))
    end

    test "a session left queued for a stale build with no waiter is picked up on the next tick", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      # the flags a real run leaves in the saved state, as after a restart of the runtime: no waiter task exists
      Runtime.replace_topic_state(rt, "t1", fn st ->
        SessionTable.update(
          st.stab_pid,
          st.stab,
          "m1",
          &Map.merge(&1, %{"access_pending_restart" => true, "restart_reason" => "stale_build"})
        )

        st
      end)

      Runtime.tick(rt)
      assert_receive {:stop, "m1"}, 15_000
      assert_receive {:reap, _}, 15_000
      assert_receive {:start, _}, 15_000
    end

    test "a stale session that is working is not reaped until idle, then moves to the current build", c do
      :persistent_term.put({FakeSession, :status}, :working)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      probe(rt)

      assert %{"dry_run" => false, "sessions" => [%{"action" => "queued"}]} =
               Runtime.handle(rt, %{"op" => "relaunch_stale", "args" => %{"dry_run" => false}})

      refute_receive {:stop, _}, 200
      refute_receive {:reap, _}, 10
      :persistent_term.put({FakeSession, :status}, :idle)
      assert_receive {:stop, "m1"}, 15_000
      assert_receive {:reap, _}, 15_000
      assert_receive {:start, _}, 15_000

      assert_receive {:pub, "m1", "t1",
                      %{
                        "type" => "build.changed",
                        "payload" => %{"from" => "old", "to" => "new", "reason" => "stale_build"}
                      }},
                     15_000
    end

    test "a session already on the current build is never touched by relaunch_stale", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      File.write!(Path.join(f.run, "bridge.bin"), Polianka.Jcode.Daemon.bin_id(f.new))
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      probe(rt)

      assert %{"sessions" => [%{"state" => "current", "action" => "skip_current"}]} =
               Runtime.handle(rt, %{"op" => "relaunch_stale", "args" => %{"dry_run" => false}})

      refute_receive {:stop, _}, 200
      refute_receive {:reap, _}, 10
    end

    test "a shared run restarts as a whole only when none of its sessions is busy", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m2", "topic" => "t2", "role" => "manager"})
      assert_receive {:start, _}
      assert_receive {:start, _}
      :persistent_term.put({FakeSession, :status, "m2"}, :working)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status, "m2"}) end)
      probe(rt)
      rows = Runtime.handle(rt, %{"op" => "relaunch_stale"})["sessions"]
      assert %{"action" => "waiting: shared run busy"} = Enum.find(rows, &(&1["session"] == "m1"))

      assert %{"action" => "waiting: a turn, ask or background task runs (working)"} =
               Enum.find(rows, &(&1["session"] == "m2"))

      assert %{"accepted" => true, "dry_run" => false} =
               Runtime.handle(rt, %{"op" => "relaunch_stale", "args" => %{"dry_run" => false}})

      refute_receive {:stop, _}, 200
      :persistent_term.put({FakeSession, :status, "m2"}, :idle)
      assert_receive {:stop, "m1"}, 15_000
      assert_receive {:stop, "m2"}, 15_000
      assert_receive {:reap, _}, 15_000
      refute_receive {:reap, _}, 200
      assert_receive {:start, _}, 15_000
      assert_receive {:start, _}, 15_000
    end

    # a worker of topic t1 on its own run dir (as every child has) whose daemon runs the old build
    defp stale_worker(rt, f, c, sid, topic) do
      run = Path.join(c.root, "run-#{sid}")
      File.mkdir_p!(run)
      File.write!(Path.join(run, "bridge.bin"), Polianka.Jcode.Daemon.bin_id(f.old))
      Runtime.handle(rt, %{"op" => "spawn", "session" => sid, "topic" => topic, "role" => "worker"})
      home = Path.join(c.root, "home-#{sid}")

      Runtime.replace_topic_state(rt, "t1", fn st ->
        SessionTable.put(st.stab_pid, Map.merge(SessionTable.get(st.stab, sid), %{"run" => run, "home" => home}))
        st
      end)

      run
    end

    test "restarting the topic manager moves its idle stale children onto the current build, other topics stay", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      run2 = stale_worker(rt, f, c, "w2", "t2")
      for _ <- 1..3, do: assert_receive({:start, _})
      probe(rt)
      assert %{"accepted" => true} = Runtime.handle(rt, %{"op" => "relaunch_root", "topic" => "t1"})
      assert_receive {:stop, "m1"}, 15_000
      assert_receive {:stop, "w1"}, 15_000
      assert_receive {:reap, ^run1}, 15_000
      assert_receive {:start, _}, 15_000
      assert_receive {:start, _}, 15_000

      assert_receive {:pub, "w1", "t1", %{"type" => "build.changed", "payload" => %{"from" => "old", "to" => "new"}}},
                     15_000

      # the worker of the other topic is left alone
      refute_received {:stop, "w2"}
      refute_received {:reap, ^run2}
    end

    test "a stale-build relaunch with a slow reap does not block the topic edge, then starts the child", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)

      {_, rt} =
        start(c,
          jcode_bin: f.cur,
          root_watch_ms: 0,
          build_poll_ms: 10,
          reap: fn run ->
            # only the child's run is slow: the manager's own reap is not what this test is about
            if Path.basename(run) == "run-w1" do
              send(me, {:reap, run, self()})
              receive do: (:go -> :ok), after: (5_000 -> :ok)
            end
          end
        )

      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      stale_worker(rt, f, c, "w1", "t1")
      for _ <- 1..2, do: assert_receive({:start, _})
      probe(rt)
      assert %{"accepted" => true} = Runtime.handle(rt, %{"op" => "relaunch_root", "topic" => "t1"})
      assert_receive {:reap, _run, reaper}, 15_000
      edge = TopicEdge.whereis(rt, "t1")

      started = fn started, ms ->
        receive do
          {:start, o} -> o[:id] == "w1" or started.(started, ms)
        after
          ms -> false
        end
      end

      # the edge answers while the reap runs (the relaunch job is off the callback), and nothing started yet
      assert is_map(:sys.get_state(edge, 500))
      refute started.(started, 100)

      send(reaper, :go)
      assert started.(started, 15_000)

      assert_receive {:pub, "w1", "t1", %{"type" => "build.changed", "payload" => %{"from" => "old", "to" => "new"}}},
                     15_000
    end

    test "a busy child of the restarted manager waits for its turn to end, then moves", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      :persistent_term.put({FakeSession, :status, "w1"}, :working)

      on_exit(fn ->
        :persistent_term.erase({FakeSession, :status})
        :persistent_term.erase({FakeSession, :status, "w1"})
      end)

      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      for _ <- 1..2, do: assert_receive({:start, _})
      probe(rt)
      assert %{"accepted" => true} = Runtime.handle(rt, %{"op" => "relaunch_root", "topic" => "t1"})
      assert_receive {:stop, "m1"}, 15_000
      # the turn of w1 is never cut: nothing stops it while it works
      refute_receive {:stop, "w1"}, 300
      refute_received {:reap, ^run1}
      assert %{"access_pending_restart" => true, "restart_reason" => "topic_restart"} = Runtime.sessions(rt)["w1"]
      :persistent_term.put({FakeSession, :status, "w1"}, :idle)
      assert_receive {:stop, "w1"}, 15_000
      assert_receive {:reap, ^run1}, 15_000
    end

    test "a running swarm helper on the child's home does not hold a topic restart", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      # a helper that still runs in the worker's daemon: the manual relaunch waits for it, a topic restart does not
      home = Path.join(c.root, "home-w1")
      File.mkdir_p!(Path.join(home, "state/swarm"))

      File.write!(
        Path.join(home, "state/swarm/s.json"),
        JSON.encode!(%{"updated_at_unix_ms" => 1, "members" => [%{"session_id" => "helper", "status" => "running"}]})
      )

      for _ <- 1..2, do: assert_receive({:start, _})
      probe(rt)
      Runtime.handle(rt, %{"op" => "relaunch_root", "topic" => "t1"})
      assert_receive {:stop, "w1"}, 15_000
      assert_receive {:reap, ^run1}, 15_000
    end

    test "reopening the manager (resume) queues the same relaunch for its topic's children", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      for _ <- 1..2, do: assert_receive({:start, _})
      Runtime.handle(rt, %{"op" => "pause", "session" => "m1"})
      assert_receive {:stop, "m1"}, 15_000
      probe(rt)
      refute_received {:stop, "w1"}
      Runtime.handle(rt, %{"op" => "resume", "session" => "m1"})
      assert_receive {:stop, "w1"}, 15_000
      assert_receive {:reap, ^run1}, 15_000
    end

    test "a manager that comes back before the first build probe queues its children when the probe arrives", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      for _ <- 1..2, do: assert_receive({:start, _})
      Runtime.handle(rt, %{"op" => "relaunch_root", "topic" => "t1"})
      assert_receive {:stop, "w1"}, 15_000
      assert_receive {:reap, ^run1}, 15_000
    end

    test "closing a topic stops its sessions once idle, reaps the child's run, and reopening resumes the children", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)

      {_, rt} =
        start(c,
          jcode_bin: f.cur,
          root_watch_ms: 0,
          build_poll_ms: 10,
          close_resume_gap_ms: 10,
          reap: &send(me, {:reap, &1})
        )

      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      run2 = stale_worker(rt, f, c, "w2", "t2")
      for _ <- 1..3, do: assert_receive({:start, _})

      assert %{"accepted" => true, "queued" => ["m1", "w1"]} =
               Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1"})

      assert_receive {:stop, "w1"}, 15_000
      assert_receive {:stop, "m1"}, 15_000
      assert_receive {:reap, ^run1}, 15_000

      assert_receive {:pub, "w1", "t1", %{"type" => "session.paused", "payload" => %{"reason" => "manager_close"}}},
                     15_000

      # each session's close runs off the topic edge: the rows are paused when its own job reports
      Polianka.TestWait.until(fn ->
        match?(%{"status" => "paused", "status_reason" => "manager_close"}, Runtime.sessions(rt)["w1"]) and
          match?(%{"status" => "paused", "status_reason" => "manager_close"}, Runtime.sessions(rt)["m1"])
      end)

      # the other topic is left alone
      refute_received {:stop, "w2"}
      refute_received {:reap, ^run2}
      # reopening the manager brings the child back on a fresh daemon, one after another
      # reopen attaches the topic first, as the jcode CLI does
      Polianka.TestLease.hold(rt, ["t1"])
      Runtime.handle(rt, %{"op" => "resume", "session" => "m1"})
      assert_receive {:start, _}, 15_000
      assert_receive {:start, _}, 15_000
      assert %{"status" => "live"} = Runtime.sessions(rt)["w1"]
      assert %{"status" => "live"} = Runtime.sessions(rt)["m1"]
    end

    test "closing a topic now interrupts a running turn, reaps the run, keeps queued messages, and reopening resumes",
         c do
      :persistent_term.put({FakeSession, :status}, :idle)
      :persistent_term.put({FakeSession, :status, "w1"}, :working)

      on_exit(fn ->
        :persistent_term.erase({FakeSession, :status})
        :persistent_term.erase({FakeSession, :status, "w1"})
      end)

      me = self()
      f = stale_fixture(c)

      {_, rt} =
        start(c,
          jcode_bin: f.cur,
          root_watch_ms: 0,
          build_poll_ms: 10,
          close_resume_gap_ms: 10,
          reap: &send(me, {:reap, &1})
        )

      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      run2 = stale_worker(rt, f, c, "w2", "t2")
      for _ <- 1..3, do: assert_receive({:start, _})

      assert %{"accepted" => true, "closed" => ["m1", "w1"], "shared_runs" => []} =
               Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1", "now" => true})

      # nothing waits for the turn: both stop at once and the child's run is reaped
      assert_received {:stop, "w1"}
      assert_received {:stop, "m1"}
      assert_received {:reap, ^run1}
      refute_received {:stop, "w2"}
      refute_received {:reap, ^run2}
      assert %{"status" => "paused", "status_reason" => "manager_close"} = Runtime.sessions(rt)["w1"]
      # text for the paused child waits in its queue (parked) until it is resumed
      Runtime.replace_topic_state(rt, "t1", fn st ->
        Polianka.Edge.Runtime.Parked.park(st, "w1", "do the next thing")
      end)

      refute_receive {:fake, {:send_message, "w1", "do the next thing"}}, 200
      assert %{"status" => "paused", "status_reason" => "manager_close"} = Runtime.sessions(rt)["m1"]
      assert %{"status" => "live"} = Runtime.sessions(rt)["w2"]

      :persistent_term.put({FakeSession, :status, "w1"}, :idle)
      # reopen attaches the topic first, as the jcode CLI does
      Polianka.TestLease.hold(rt, ["t1"])
      Runtime.handle(rt, %{"op" => "resume", "session" => "m1"})
      assert_receive {:start, _}, 15_000
      assert_receive {:start, _}, 15_000
      # the parked message is handed to the resumed session
      assert_receive {:fake, {:send_message, "w1", "do the next thing"}}, 15_000
      assert %{"status" => "live"} = Runtime.sessions(rt)["w1"]
    end

    test "closing a topic now leaves a run that another topic's session shares and says so", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      stale_worker(rt, f, c, "w2", "t2")

      Runtime.replace_topic_state(rt, "t1", fn st ->
        SessionTable.update(st.stab_pid, st.stab, "w2", &Map.put(&1, "run", run1))
        st
      end)

      for _ <- 1..3, do: assert_receive({:start, _})

      assert %{"closed" => ["m1", "w1"], "shared_runs" => [^run1]} =
               Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1", "now" => true})

      assert_received {:stop, "w1"}
      refute_received {:reap, ^run1}
      assert %{"status" => "live"} = Runtime.sessions(rt)["w2"]
    end

    test "closing a topic now with a slow reap does not block the topic edge, and answers when the reap is done", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      me = self()
      f = stale_fixture(c)

      {_, rt} =
        start(c,
          jcode_bin: f.cur,
          root_watch_ms: 0,
          build_poll_ms: 10,
          reap: fn run ->
            send(me, {:reap, run, self()})
            receive do: (:go -> :ok), after: (5_000 -> :ok)
          end
        )

      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      stale_worker(rt, f, c, "w1", "t1")
      for _ <- 1..2, do: assert_receive({:start, _})

      closing = Task.async(fn -> Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1", "now" => true}) end)
      assert_receive {:reap, _run, reaper}, 5_000
      edge = TopicEdge.whereis(rt, "t1")

      # the edge answers while the reap runs, and the rows are still live until the job reports
      assert is_map(:sys.get_state(edge, 500))
      assert %{"status" => "live"} = Runtime.sessions(rt)["w1"]
      assert Task.yield(closing, 0) == nil

      # every reap of the close waits for :go
      release = fn release ->
        receive do
          {:reap, _, pid} ->
            send(pid, :go)
            release.(release)
        after
          300 -> :ok
        end
      end

      # a second close while the first runs does not stop or reap again
      assert %{"dup" => true} = Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1", "now" => true})
      refute_receive {:reap, _, _}, 100

      send(reaper, :go)
      release.(release)
      assert %{"accepted" => true, "closed" => ["m1", "w1"]} = Task.await(closing, 5_000)
      assert %{"status" => "paused", "status_reason" => "manager_close"} = Runtime.sessions(rt)["w1"]
    end

    test "closing a topic never cuts a running turn: the child stops after it ends", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      :persistent_term.put({FakeSession, :status, "w1"}, :working)

      on_exit(fn ->
        :persistent_term.erase({FakeSession, :status})
        :persistent_term.erase({FakeSession, :status, "w1"})
      end)

      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      for _ <- 1..2, do: assert_receive({:start, _})
      Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1"})
      assert_receive {:stop, "m1"}, 15_000
      refute_receive {:stop, "w1"}, 300
      refute_received {:reap, ^run1}

      assert %{"status" => "live", "restart_reason" => "manager_close", "access_pending_restart" => true} =
               Runtime.sessions(rt)["w1"]

      :persistent_term.put({FakeSession, :status, "w1"}, :idle)
      assert_receive {:stop, "w1"}, 15_000
      assert_receive {:reap, ^run1}, 15_000
      assert %{"status" => "paused", "status_reason" => "manager_close"} = Runtime.sessions(rt)["w1"]
    end

    test "a manager reopened while a child's close still waits for its turn keeps that child running", c do
      :persistent_term.put({FakeSession, :status}, :idle)
      :persistent_term.put({FakeSession, :status, "w1"}, :working)

      on_exit(fn ->
        :persistent_term.erase({FakeSession, :status})
        :persistent_term.erase({FakeSession, :status, "w1"})
      end)

      me = self()
      f = stale_fixture(c)
      {_, rt} = start(c, jcode_bin: f.cur, root_watch_ms: 0, build_poll_ms: 10, reap: &send(me, {:reap, &1}))
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      run1 = stale_worker(rt, f, c, "w1", "t1")
      for _ <- 1..2, do: assert_receive({:start, _})
      Runtime.handle(rt, %{"op" => "close_topic", "topic" => "t1"})
      assert_receive {:stop, "m1"}, 15_000
      # reopen attaches the topic first, as the jcode CLI does
      Polianka.TestLease.hold(rt, ["t1"])
      Runtime.handle(rt, %{"op" => "resume", "session" => "m1"})
      # the close is cancelled: w1 is never paused (its old build still queues it for a topic restart, turn first)
      refute_receive {:stop, "w1"}, 300
      refute_received {:reap, ^run1}
      assert %{"status" => "live", "restart_reason" => r} = Runtime.sessions(rt)["w1"]
      refute r == "manager_close"
    end

    test "a manager that is only slow to answer info is not stopped; it is relaunched after many slow looks", c do
      :persistent_term.put({FakeSession, :status}, :slow)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      {_, rt} = start(c, root_watch_ms: 10, mgr_backoff_ms: [10], mgr_slow_looks: 40)
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      # at least 5 looks go by (each logs an :info call) and the busy manager is left alone
      for _ <- 1..5, do: assert_receive({:fake, {:info, "m1"}}, 1000)
      refute_receive {:stop, "m1"}, 10
      refute_receive {:pub, "m1", "t1", %{"type" => "topic.relaunched"}}, 10
      # a manager that stays unresponsive for the whole budget of looks is finally relaunched
      assert_receive {:stop, "m1"}, 15_000

      assert_receive {:pub, "m1", "t1", %{"type" => "topic.relaunched", "payload" => %{"why" => "unresponsive"}}},
                     15_000
    end

    test "a manager that answers again after some slow looks is never stopped", c do
      :persistent_term.put({FakeSession, :status}, :slow)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      {_, rt} = start(c, root_watch_ms: 10, mgr_backoff_ms: [10], mgr_slow_looks: 1000)
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      for _ <- 1..3, do: assert_receive({:fake, {:info, "m1"}}, 1000)
      :persistent_term.put({FakeSession, :status}, :idle)
      for _ <- 1..3, do: assert_receive({:fake, {:info, "m1"}}, 1000)
      refute_receive {:stop, "m1"}, 50
    end

    test "a root gone past stale_after emits one topic.stale no_root row (R11)", c do
      :persistent_term.put({FakeSession, :status}, :errored)
      on_exit(fn -> :persistent_term.erase({FakeSession, :status}) end)
      {_, rt} = start(c, root_watch_ms: 20, mgr_backoff_ms: [10_000], stale_after_ms: 50)
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})

      assert_receive {:pub, "m1", "t1",
                      %{
                        "type" => "topic.stale",
                        "payload" => %{
                          "kind" => "no_root",
                          "key" => "no_root:" <> _,
                          "takeaway" => "t1 has sessions but no root" <> _
                        }
                      }},
                     15_000

      refute_receive {:pub, "m1", "t1", %{"type" => "topic.stale"}}, 200
    end

    test "set_access refuses a widening without confirm_widen (G26)", c do
      {_, rt} = start(c, restart_poll_ms: 10, session: Polianka.Edge.RuntimeTest.CallSession)
      Runtime.handle(rt, spawn_cmd("aw1"))
      assert_receive {:start, _}
      wide = %{"write" => ["/somewhere/else"], "network" => "on"}

      assert %{"accepted" => false, "error" => "confirm_needed" <> _, "widens" => [_ | _]} =
               Runtime.handle(rt, %{"op" => "set_access", "args" => %{"node" => "aw1", "access" => wide}})

      refute_receive {:pub, "aw1", _, %{"type" => "session.access_changed"}}, 100

      assert %{"accepted" => true, "widened" => true} =
               Runtime.handle(rt, %{
                 "op" => "set_access",
                 "args" => %{"node" => "aw1", "access" => wide, "confirm_widen" => true}
               })

      assert_receive {:pub, "aw1", "t1", %{"type" => "session.access_changed", "payload" => %{"widened" => true}}}
      # narrowing back applies without a confirm
      assert %{"accepted" => true, "widened" => false} =
               Runtime.handle(rt, %{
                 "op" => "set_access",
                 "args" => %{"node" => "aw1", "access" => %{"write" => [], "network" => "off"}}
               })
    end

    test "set_settings: pace and plan change with no restart, publish an event and tell the session", c do
      {_, rt} = start(c, restart_poll_ms: 10, session: Polianka.Edge.RuntimeTest.CallSession)
      Runtime.handle(rt, spawn_cmd("st1"))
      assert_receive {:start, _}

      assert %{"accepted" => true} =
               Runtime.handle(rt, %{
                 "op" => "set_settings",
                 "actor" => "human",
                 "args" => %{"node" => "st1", "setting" => "pace", "value" => "together"}
               })

      assert_receive {:pub, "st1", "t1",
                      %{
                        "type" => "session.settings_changed",
                        "payload" => %{"setting" => "pace", "to" => "together"} = pl
                      }}

      assert pl["settings"]["pace"] == "together"
      assert pl["from"] == "solo"
      refute_receive {:stop, "st1"}, 300

      assert %{"accepted" => true} =
               Runtime.handle(rt, %{
                 "op" => "set_settings",
                 "args" => %{"node" => "st1", "setting" => "plan", "value" => "first"}
               })

      assert_receive {:pub, "st1", "t1",
                      %{"type" => "session.settings_changed", "payload" => %{"setting" => "plan", "settings" => s}}}

      assert s["plan"] == "first" and s["pace"] == "together"
      refute_receive {:stop, "st1"}, 300

      # a bad value and an unchanged value are not events
      assert %{"error" => _} =
               Runtime.handle(rt, %{
                 "op" => "set_settings",
                 "args" => %{"node" => "st1", "setting" => "pace", "value" => "x"}
               })

      Runtime.handle(rt, %{
        "op" => "set_settings",
        "args" => %{"node" => "st1", "setting" => "plan", "value" => "first"}
      })

      refute_receive {:pub, "st1", _, %{"type" => "session.settings_changed"}}, 200
    end

    test "set_settings access: widening needs a confirm, narrowing does not, and the sandbox relaunches", c do
      {_, rt} = start(c, restart_poll_ms: 10, session: Polianka.Edge.RuntimeTest.CallSession)
      Runtime.handle(rt, spawn_cmd("st2"))
      assert_receive {:start, _}
      wait_status(rt, "st2", "live", 300)
      cmd = %{"op" => "set_settings", "args" => %{"node" => "st2", "setting" => "access", "value" => ["code", "jobs"]}}

      assert %{"accepted" => false, "error" => "confirm_needed" <> _} = Runtime.handle(rt, cmd)
      refute_receive {:pub, "st2", _, %{"type" => "session.access_changed"}}, 100

      assert %{"accepted" => true} = Runtime.handle(rt, put_in(cmd, ["args", "confirm_widen"], true))
      assert_receive {:pub, "st2", "t1", %{"type" => "session.access_changed"}}
      assert_receive {:pub, "st2", "t1", %{"type" => "session.settings_changed", "payload" => %{"settings" => s}}}
      assert s["access"] == ["code", "jobs"]
      assert_receive {:stop, "st2"}, 15_000

      assert %{"accepted" => true} =
               Runtime.handle(rt, %{
                 "op" => "set_settings",
                 "args" => %{"node" => "st2", "setting" => "access", "value" => ["read"]}
               })

      assert_receive {:pub, "st2", "t1", %{"type" => "session.settings_changed", "payload" => %{"settings" => s2}}}
      assert s2["access"] == ["read"]
    end

    test "an access request card: allow applies the proposed access and tells the session after the restart; deny tells it now",
         c do
      {_, rt} = start(c, restart_poll_ms: 10, session: Polianka.Edge.RuntimeTest.CallSession)
      Runtime.handle(rt, spawn_cmd("ar1"))
      assert_receive {:start, _}
      prop = %{"write" => ["/x"], "network" => "on"}

      ask = %{
        "id" => "a_1",
        "session" => "ar1",
        "access" => %{
          "op" => "request",
          "session" => "ar1",
          "session_name" => "w",
          "proposed" => prop,
          "lines" => ["+ network: on"]
        }
      }

      Runtime.edge_send(rt, "t1", {:root_handler, :access, ask, %{"option" => "allow", "via" => "web"}})
      assert_receive {:pub, "ar1", "t1", %{"type" => "session.access_changed"} = ev}, 15_000
      assert inspect(ev) =~ "/x"
      assert_receive {:stop, "ar1"}, 15_000
      assert_receive {:start, _}, 15_000
      assert_receive {:fake, {:send_message, "ar1", "[polianka] access granted: " <> _}}, 15_000

      Runtime.edge_send(
        rt,
        "t1",
        {:root_handler, :access, %{ask | "id" => "a_2"}, %{"option" => "deny", "text" => "not now"}}
      )

      assert_receive {:fake,
                      {:send_message, "ar1", "[polianka access] Lili denied your access request a_2" <> _ = text2}},
                     15_000

      assert text2 =~ "not now"
      refute_receive {:stop, "ar1"}, 100
    end

    test "a project roots card: Lili's approve saves the roots to topic settings, a manager answer or reject does not",
         c do
      # an earlier test leaves xhigh refused in the shared fake,
      # so this spawn names its own level and does not depend on it
      :persistent_term.put({CallSession, :reply}, fn _ -> {:ok, %{"ev" => "ok"}} end)

      # the roots file is shared by every test in the run: start t1 with
      # no approved roots, so the patch is exactly the one path
      Polianka.ProjectRoots.record("t1", [])
      {_, rt} = start(c, restart_poll_ms: 10, session: Polianka.Edge.RuntimeTest.CallSession)

      Runtime.handle(rt, %{
        "op" => "spawn",
        "session" => "m1",
        "topic" => "t1",
        "role" => "manager",
        "thinking" => "high"
      })

      assert_receive {:start, _}
      p1 = Path.join([c.root, "pe-roots", "proj", "a"])

      ask = %{
        "id" => "a_r",
        "session" => "m1",
        "irreversible_class" => "access",
        "access" => %{"op" => "project_roots", "session" => "m1", "paths" => [p1]}
      }

      Runtime.edge_send(
        rt,
        "t1",
        {:root_handler, :access, ask, %{"option" => "approve", "actor" => "manager", "via" => "delegation"}}
      )

      Runtime.edge_send(rt, "t1", {:root_handler, :access, ask, %{"option" => "reject", "via" => "web"}})
      refute_receive {:pub, _, "t1", %{"type" => "topic.settings_changed"}}, 200

      Runtime.edge_send(
        rt,
        "t1",
        {:root_handler, :access, ask, %{"option" => "approve", "actor" => "human", "via" => "web"}}
      )

      assert_receive {:pub, _, "t1",
                      %{"type" => "topic.settings_changed", "payload" => %{"patch" => %{"project_roots" => [r]}}}},
                     15_000

      assert r["path"] == p1 and r["by"] == "human"
      # the roots file is a cache written off the topic edge: it lands right after the event
      assert Enum.any?(1..100, fn _ -> p1 in Polianka.ProjectRoots.for_topic("t1") or (Process.sleep(20) && false) end)
      refute_receive {:stop, "m1"}, 100
    end

    test "a folder move card: Lili's allow runs the previewed move, deny moves nothing, a manager answer counts only when routed to it",
         c do
      me = self()
      mover = fn tid, to, hash, opts -> send(me, {:moved, tid, to, hash, opts[:actor]}) && {:ok, %{"to" => to}} end
      {_, rt} = start(c, restart_poll_ms: 10, session: Polianka.Edge.RuntimeTest.CallSession, topic_move: mover)
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}

      acc = %{
        "op" => "topic_move",
        "session" => "m1",
        "topic" => "t1",
        "to" => "/x/new/t1",
        "dir" => "/x/new",
        "hash" => "h1"
      }

      ask = %{"id" => "a_mv", "session" => "m1", "irreversible_class" => "access", "access" => acc}
      answer = fn a, ans -> Runtime.edge_send(rt, "t1", {:root_handler, :access, a, ans}) end

      answer.(ask, %{"option" => "deny", "actor" => "human", "via" => "web"})
      answer.(ask, %{"option" => "allow", "actor" => "manager", "via" => "delegation"})
      refute_receive {:moved, _, _, _, _}, 200

      answer.(ask, %{"option" => "allow", "actor" => "human", "via" => "web"})
      assert_receive {:moved, "t1", "/x/new/t1", "h1", "human"}, 5_000

      routed = put_in(ask, ["access", "route"], "manager")
      answer.(routed, %{"option" => "allow", "actor" => "manager", "via" => "delegation"})
      assert_receive {:moved, "t1", "/x/new/t1", "h1", "manager"}, 5_000
      # an allowed move card never widens the manager's own access
      refute_receive {:stop, "m1"}, 100
    end

    test "a topic access card: Lili's allow records one topic grant that sessions get nothing from (no relaunch); a manager answer or deny records nothing",
         c do
      gp = Path.join(c.root, "grants.json")
      {_, rt} = start(c, restart_poll_ms: 10, session: Polianka.Edge.RuntimeTest.CallSession, grants_path: gp)
      Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
      assert_receive {:start, _}
      Runtime.handle(rt, spawn_cmd("k1"))
      assert_receive {:start, _}
      prop = %{"jobs" => true, "network" => "on", "write" => ["/x/y/**"]}

      ask = %{
        "id" => "a_tg",
        "session" => "m1",
        "irreversible_class" => "access",
        "access" => %{
          "op" => "topic_grant",
          "session" => "m1",
          "topic" => "t1",
          "proposed" => prop,
          "lines" => ["+ jobs", "+ network: on"]
        }
      }

      Runtime.edge_send(
        rt,
        "t1",
        {:root_handler, :access, ask, %{"option" => "allow", "actor" => "manager", "via" => "delegation"}}
      )

      Runtime.edge_send(rt, "t1", {:root_handler, :access, ask, %{"option" => "deny", "via" => "web"}})
      Process.sleep(200)
      assert Polianka.Broker.Grants.list(gp) == []

      Runtime.edge_send(
        rt,
        "t1",
        {:root_handler, :access, ask, %{"option" => "allow", "actor" => "human", "via" => "web"}}
      )

      [g] = poll_until(fn -> Polianka.Broker.Grants.list(gp) end, &(length(&1) == 1))
      assert g["class"] == "access" and g["topic"] == "t1" and g["scope"]["access"] == prop
      assert g["expires_at"] == nil
      # sessions get nothing automatically: no relaunch, no new sandbox
      refute_receive {:stop, "k1"}, 200
      refute_receive {:stop, "m1"}, 100
      # the topic's jobs patterns come from the grant: no card per job
      assert Polianka.TopicAccess.topic_job_patterns("t1", gp) == ["*"]
      assert Polianka.TopicAccess.topic_job_patterns("t2", gp) == []
    end
  end

  test "a child of an adopted topic gets its own home (login seeded) and daemon; an access grant restarts it at once with a new daemon",
       c do
    me = self()
    base = Path.join(System.tmp_dir!(), "pe-ch-#{System.unique_integer([:positive])}")
    mh = Path.join(base, "mh")
    cwd = Path.join(base, "proj")
    File.mkdir_p!(mh)
    File.mkdir_p!(cwd)
    File.write!(Path.join(base, "auth-target.json"), "{}")
    File.ln_s!(Path.join(base, "auth-target.json"), Path.join(mh, "auth.json"))
    File.write!(Path.join(mh, "config.toml"), "x = 1\n")
    # an older child that ran inside the manager's home keeps its jcode session
    File.mkdir_p!(Path.join(mh, "sessions"))
    File.write!(Path.join(mh, "polianka-session.old1.json"), ~s({"id":"old1","jsid":"session_old"}))
    File.write!(Path.join([mh, "sessions", "session_old.json"]), "{}")

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        session: Polianka.Edge.RuntimeTest.CallSession,
        reap: fn run -> send(me, {:reap, run}) end,
        legacy: [
          %{
            "session" => "m1",
            "topic" => "t1",
            "role" => "manager",
            "home" => mh,
            "run" => Path.join(base, "mrun"),
            "cwd" => cwd,
            "name" => "manager"
          }
        ]
      )

    Runtime.handle(rt, spawn_cmd("k1"))
    assert_receive {:start, o}, 15_000

    o =
      if o[:id] == "k1",
        do: o,
        else:
          (
            assert_receive({:start, o2}, 2000)
            o2
          )

    assert o[:id] == "k1"
    assert o[:home] == Path.join([mh, "sessions", "polianka", "k1", "jcode", "home"])
    assert File.read!(Path.join(o[:home], "auth.json")) == "{}"
    assert File.read!(Path.join(o[:home], "config.toml")) == "x = 1\n"
    assert o[:run] != Path.join(base, "mrun") and byte_size(Path.join(o[:run], "jcode-api.sock")) < 108
    {home2, _} = Runtime.child_home(%{"home" => mh}, %{"id" => "old1"})

    assert %{"jsid" => "session_old"} =
             Polianka.Persist.get(:session_state, Path.join(home2, "polianka-session.old1.json"))

    assert File.exists?(Path.join([home2, "sessions", "session_old.json"]))
    # an allowed access request applies now: stop, new daemon, start, then the session is told
    prop = %{"write" => [Path.join(base, "out")]}

    ask = %{
      "id" => "a_9",
      "session" => "k1",
      "access" => %{
        "op" => "request",
        "session" => "k1",
        "session_name" => "w",
        "proposed" => prop,
        "lines" => ["+ write"]
      }
    }

    Runtime.edge_send(rt, "t1", {:root_handler, :access, ask, %{"option" => "allow", "via" => "web"}})
    assert_receive {:stop, "k1"}, 15_000
    run = o[:run]
    assert_receive {:reap, ^run}, 15_000
    # other starts (the manager's) may arrive first
    o3 =
      Enum.find_value(1..5, fn _ ->
        receive do
          {:start, x} -> if x[:id] == "k1", do: x
        after
          2000 -> :none
        end
      end)

    assert o3[:id] == "k1"
    assert_receive {:fake, {:send_message, "k1", "[polianka] access granted: " <> _}}, 15_000
  end

  test "an allowed request restarts a busy session at once, mid-tool", c do
    :persistent_term.put({CallSession, :reply}, fn _ -> {:ok, %{}} end)
    {_, rt} = start(c, restart_poll_ms: 10, session: Polianka.Edge.RuntimeTest.BusySession)
    Runtime.handle(rt, spawn_cmd("bd1"))
    assert_receive {:start, _}

    ask = %{
      "id" => "a_b",
      "session" => "bd1",
      "access" => %{
        "op" => "request",
        "session" => "bd1",
        "session_name" => "w",
        "proposed" => %{"network" => "on"},
        "lines" => ["+ network: on"]
      }
    }

    Runtime.edge_send(rt, "t1", {:root_handler, :access, ask, %{"option" => "allow", "via" => "web"}})
    assert_receive {:stop, "bd1"}, 15_000
    assert_receive {:start, _}, 15_000
    assert_receive {:fake, {:send_message, "bd1", "[polianka] access granted: " <> text}}, 15_000
    assert text =~ "your session restarted with it"
    refute Runtime.sessions(rt)["bd1"]["access_now"]
  end

  test "a spawned child keeps its planned access and mode (they shape its sandbox)", c do
    {_, rt} = start(c, session: Polianka.Edge.RuntimeTest.CallSession)
    Runtime.handle(rt, spawn_cmd("ka1", %{"access" => %{"write" => ["dev/out"], "network" => "on"}, "mode" => "build"}))
    s = Runtime.sessions(rt)["ka1"]
    assert s["access"] == %{"write" => ["dev/out"], "network" => "on"}
    assert s["mode"] == "build"
  end

  test "a child still in the manager's daemon is moved to its own home and daemon on the root watch tick", c do
    base = Path.join(System.tmp_dir!(), "pe-rh-#{System.unique_integer([:positive])}")
    mh = Path.join(base, "mh")
    mrun = Path.join(base, "mrun")
    cwd = Path.join(base, "proj")
    File.mkdir_p!(mh)
    File.mkdir_p!(cwd)
    :persistent_term.put({SharedSession, :runs}, %{"k2" => mrun, "k3" => Path.join(base, "own")})

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        root_watch_ms: 0,
        session: SharedSession,
        legacy: [
          %{
            "session" => "m1",
            "topic" => "t1",
            "role" => "manager",
            "home" => mh,
            "run" => mrun,
            "cwd" => cwd,
            "name" => "manager"
          }
        ]
      )

    Runtime.handle(rt, spawn_cmd("k2"))
    Runtime.handle(rt, spawn_cmd("k3"))
    for _ <- 1..3, do: assert_receive({:start, _}, 2000)
    wait_status(rt, "k2", "live", 300)
    wait_status(rt, "k3", "live", 300)
    Runtime.tick(rt)
    assert_receive {:stop, "k2"}, 15_000

    o =
      Enum.find_value(1..5, fn _ ->
        receive do
          {:start, x} -> if x[:id] == "k2", do: x
        after
          2000 -> nil
        end
      end)

    assert o
    assert o[:home] == Path.join([mh, "sessions", "polianka", "k2", "jcode", "home"]) and o[:run] != mrun
    refute_receive {:stop, "k3"}, 200
    assert Runtime.shared_run?(mrun <> "/", %{"run" => mrun})
    refute Runtime.shared_run?(mrun, %{})
  end

  test "rehome tick: probing booting children never blocks the runtime (each probe waits 250 ms)", c do
    base = Path.join(System.tmp_dir!(), "pe-rhs-#{System.unique_integer([:positive])}")
    mh = Path.join(base, "mh")
    mrun = Path.join(base, "mrun")
    cwd = Path.join(base, "proj")
    File.mkdir_p!(mh)
    File.mkdir_p!(cwd)
    slow = for i <- 1..4, do: "sl#{i}"
    :persistent_term.put({SharedSession, :slow}, slow)
    on_exit(fn -> :persistent_term.erase({SharedSession, :slow}) end)

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        root_watch_ms: 0,
        session: SharedSession,
        legacy: [
          %{
            "session" => "m1",
            "topic" => "t1",
            "role" => "manager",
            "home" => mh,
            "run" => mrun,
            "cwd" => cwd,
            "name" => "manager"
          }
        ]
      )

    for id <- slow, do: Runtime.handle(rt, spawn_cmd(id))
    for _ <- slow, do: assert_receive({:start, _}, 2000)
    for id <- slow, do: wait_status(rt, id, "live")
    Runtime.tick(rt)
    # four serial 250 ms probes inline would hold the runtime for 1 s; the runtime must answer at once
    {us, _} = :timer.tc(fn -> Runtime.topic_state(rt, "t1") end)
    assert us < 500_000
    refute_receive {:stop, _}, 600
  end

  test "a child of a native topic gets its own home (seeded from the edge home) and daemon; the manager keeps the default",
       c do
    me = self()
    eh = Path.join(c.root, "ehome")
    File.mkdir_p!(eh)
    File.write!(Path.join(eh, "auth.json"), "{}")

    {_, rt} =
      start(c,
        home: eh,
        restart_poll_ms: 10,
        session: Polianka.Edge.RuntimeTest.CallSession,
        reap: fn run -> send(me, {:reap, run}) end
      )

    Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
    assert_receive {:start, om}, 15_000
    dflt = Runtime.default_run(Runtime.topic_state(rt, "t1"))
    assert om[:home] == eh and om[:run] == dflt
    Runtime.handle(rt, spawn_cmd("n1"))

    o =
      Enum.find_value(1..5, fn _ ->
        receive do
          {:start, x} -> if x[:id] == "n1", do: x
        after
          2000 -> :none
        end
      end)

    assert o[:home] == Path.join([eh, "sessions", "polianka", "n1", "jcode", "home"])
    assert File.read!(Path.join(o[:home], "auth.json")) == "{}"
    assert o[:run] != dflt and byte_size(Path.join(o[:run], "jcode-api.sock")) < 108

    ask = %{
      "id" => "a_8",
      "session" => "n1",
      "access" => %{
        "op" => "request",
        "session" => "n1",
        "session_name" => "w",
        "proposed" => %{"write" => [Path.join(c.root, "out")]},
        "lines" => ["+ write"]
      }
    }

    Runtime.edge_send(rt, "t1", {:root_handler, :access, ask, %{"option" => "allow", "via" => "web"}})
    assert_receive {:stop, "n1"}, 15_000
    run = o[:run]
    assert_receive {:reap, ^run}, 15_000
    refute_received {:reap, ^dflt}
  end

  test "a live child whose running sandbox no longer matches its access is relaunched on the root watch tick", c do
    me = self()

    stale = fn opts ->
      send(me, {:stale_check, opts[:id], opts[:respec]})
      if opts[:id] == "rs1", do: "read-only overlays"
    end

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        root_watch_ms: 0,
        session: Polianka.Edge.RuntimeTest.CallSession,
        stale_fun: stale,
        reap: fn run -> send(me, {:reap, run}) end
      )

    Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
    assert_receive {:start, _}, 15_000
    Runtime.handle(rt, spawn_cmd("rs1"))
    Runtime.handle(rt, spawn_cmd("rs2"))
    for _ <- 1..2, do: assert_receive({:start, _}, 2000)
    # only "live" sessions are respec candidates, so wait until both launches have finished
    wait_status(rt, "rs1", "live")
    wait_status(rt, "rs2", "live")
    Runtime.tick(rt)
    assert_receive {:stale_check, "rs1", true}, 15_000
    refute_received {:stale_check, "m1", _}
    assert_receive {:stop, "rs1"}, 15_000
    assert_receive {:reap, _}, 15_000
    assert_receive {:start, o}, 15_000
    assert o[:id] == "rs1"
    refute_received {:stop, "rs2"}
    # throttled: a second tick right after does not relaunch it again
    Runtime.tick(rt)
    refute_receive {:stop, "rs1"}, 300
  end

  test "a stuck stop of a relaunching session is abandoned at access_stop_ms and retried; the restart still completes",
       c do
    me = self()
    stuck = :counters.new(1, [])

    stale = fn opts ->
      send(me, {:stale_check, opts[:id], opts[:respec]})
      if opts[:id] == "rs1", do: "read-only overlays"
    end

    # the first stop of rs1 never returns (a session that does not exit); later stops return at once
    stop = fn id ->
      send(me, {:stop, id})

      if id == "rs1" and :counters.get(stuck, 1) == 0 do
        :counters.add(stuck, 1, 1)

        receive do
          :never -> :ok
        after
          30_000 -> :ok
        end
      end

      :ok
    end

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        build_poll_ms: 10,
        access_stop_ms: 50,
        root_watch_ms: 0,
        session: Polianka.Edge.RuntimeTest.CallSession,
        stale_fun: stale,
        stop: stop,
        reap: fn run -> send(me, {:reap, run}) end
      )

    Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
    assert_receive {:start, _}, 15_000
    Runtime.handle(rt, spawn_cmd("rs1"))
    assert_receive {:start, _}, 2000
    wait_status(rt, "rs1", "live")
    Runtime.tick(rt)
    assert_receive {:stale_check, "rs1", true}, 15_000
    # the stuck attempt, abandoned at the bound: no reap while the old session may still be up
    assert_receive {:stop, "rs1"}, 15_000
    # the retry stops rs1 again; only then is its daemon reaped and the session started
    assert_receive {:stop, "rs1"}, 15_000
    assert_receive {:reap, _}, 15_000
    assert_receive {:start, o}, 15_000
    assert o[:id] == "rs1"
    refute_receive {:reap, _}, 200
  end

  test "a native child still in the edge default daemon is moved to its own daemon on the root watch tick", c do
    {_, rt} = start(c, restart_poll_ms: 10, root_watch_ms: 0, session: SharedSession)
    dflt = Runtime.default_run(Runtime.topic_state(rt, "t1"))
    :persistent_term.put({SharedSession, :runs}, %{"n2" => dflt})
    Runtime.handle(rt, spawn_cmd("n2"))
    assert_receive {:start, _}, 15_000
    Runtime.tick(rt)
    assert_receive {:stop, "n2"}, 15_000
    assert_receive {:start, o}, 15_000
    assert o[:id] == "n2" and o[:run] != dflt
  end

  defp stab_of(rows) do
    tab = :ets.new(:stab_of, [:public, :set])
    Enum.each(rows, &:ets.insert(tab, &1))
    %{stab: tab}
  end

  test "R2: Lili naming a live child in a manager message selects that child for a note" do
    st =
      stab_of(%{
        "m" => %{"id" => "m", "topic" => "t", "role" => "manager", "status" => "live", "name" => "manager"},
        "a" => %{"id" => "a", "topic" => "t", "status" => "live", "name" => "parser"},
        "b" => %{"id" => "b", "topic" => "t", "status" => "live", "name" => "parser-v2"},
        "c" => %{"id" => "c", "topic" => "t", "status" => "stopped", "name" => "lexer"},
        "d" => %{"id" => "d", "topic" => "t", "status" => "live", "name" => "db"},
        "e" => %{"id" => "e", "topic" => "u", "status" => "live", "name" => "parser"}
      })

    assert Runtime.named_children(st, "t", "m", "tell Parser to stop; lexer and db too") == ["a"]
    assert Runtime.named_children(st, "t", "m", "parser-v2 please") == ["b"]
  end

  test "audit b2#6: grant_needs_lili: agents never pick grant_* or answer a grant proposal", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}

    r =
      Runtime.handle(rt, %{
        "op" => "answer_ask",
        "node" => "s1",
        "actor" => "agent",
        "args" => %{"ask" => "g1", "option" => "grant_always", "ask_record" => %{"irreversible_class" => "upload"}}
      })

    assert inspect(r) =~ "grant_needs_lili"

    r =
      Runtime.handle(rt, %{
        "op" => "answer_ask",
        "node" => "s1",
        "args" => %{
          "actor" => "manager",
          "ask" => "g2",
          "option" => "approve",
          "ask_record" => %{"gate" => %{"proposal" => %{"kind" => "grant"}}}
        }
      })

    assert inspect(r) =~ "grant_needs_lili"
    refute_receive {:fake, {:answer, "s1", _}}, 100
    assert Runtime.grant_answer?(%{"option" => "grant_session"})
    refute Runtime.grant_answer?(%{"option" => "approve", "ask_record" => %{"gate" => %{"fingerprint" => "f"}}})
    refute Runtime.grant_answer?(%{"ask_record" => %{"gate" => %{"proposal" => %{}}}})

    r =
      Runtime.handle(rt, %{
        "op" => "answer_ask",
        "node" => "s1",
        "actor" => "human",
        "args" => %{"ask" => "g3", "option" => "grant_always"}
      })

    refute inspect(r) =~ "grant_needs_lili"
  end

  test "R27: agents cannot answer access or action cards", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}

    r =
      Runtime.handle(rt, %{
        "op" => "answer_ask",
        "node" => "s1",
        "actor" => "agent",
        "args" => %{"ask" => "a9", "option" => "Start", "ask_record" => %{"irreversible_class" => "access"}}
      })

    assert inspect(r) =~ "access_needs_lili"
    refute_receive {:fake, {:answer, "s1", _}}, 100

    r =
      Runtime.handle(rt, %{
        "op" => "answer_ask",
        "node" => "s1",
        "actor" => "manager",
        "args" => %{"ask" => "a8", "irreversible_class" => "action"}
      })

    assert inspect(r) =~ "action_needs_lili"
    assert Runtime.human_actor?(%{"actor" => "human"}) and not Runtime.human_actor?(%{"actor" => "agent"})
  end

  test "#8 (TS asks.ts:393): the manager answers an access card under Lili's delegation; never a grant", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}

    r =
      Runtime.handle(rt, %{
        "op" => "answer_ask",
        "node" => "s1",
        "actor" => "manager",
        "args" => %{
          "ask" => "a7",
          "option" => "approve",
          "actor" => "manager",
          "via" => "delegation",
          "ask_record" => %{"irreversible_class" => "access"}
        }
      })

    refute inspect(r) =~ "needs_lili"

    r =
      Runtime.handle(rt, %{
        "op" => "answer_ask",
        "node" => "s1",
        "actor" => "manager",
        "args" => %{
          "ask" => "a6",
          "option" => "grant_topic",
          "actor" => "manager",
          "via" => "delegation",
          "ask_record" => %{"irreversible_class" => "access"}
        }
      })

    assert inspect(r) =~ "grant_needs_lili"
  end

  test "an action card answered with an unknown option is refused, not reported as success", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}

    r =
      Runtime.handle(rt, %{
        "op" => "answer_ask",
        "node" => "s1",
        "actor" => "human",
        "args" => %{"ask" => "a5", "option" => "maybe", "ask_record" => %{"irreversible_class" => "action"}}
      })

    assert inspect(r) =~ "option must be one of"
  end

  test "a command without an actor is not treated as Lili" do
    refute Runtime.human_actor?(%{})
    refute Runtime.human_actor?(%{"actor" => nil})
  end

  test "an answer to a session that died does not crash the runtime", c do
    {pid, rt} = start(c, session: GoneSession)
    Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
    assert_receive {:start, _}

    Runtime.handle(rt, %{
      "op" => "answer_ask",
      "node" => "s1",
      "actor" => "human",
      "args" => %{"ask" => "a1", "text" => "yes"}
    })

    Process.sleep(100)
    assert Process.alive?(pid)
    assert is_map(Runtime.topic_state(rt, "t1"))
  end

  test "R53: capabilities report the sandbox mode" do
    caps = Polianka.Edge.Runtime.capabilities()
    assert "stream" in caps
    assert Enum.any?(caps, &(&1 in ["sandbox.bwrap", "sandbox.off"]))
  end

  test "R46: land notice names sha and deploy hint" do
    t =
      HostDeps.landed_text(%{
        name: "w1",
        sha: "abcdef1234567",
        files: ["a", "b"],
        lines: 9,
        commits: 2,
        tests: "ok"
      })

    assert t =~ "w1 landed worktree"
    assert t =~ "abcdef1234: " or t =~ "abcdef1234 "
    assert t =~ "2 files"
    assert t =~ "hub_action deploy abcdef1234"
  end

  describe "J29 root custom message" do
    test "delivers with no_reply or as a steer, dedupes by msg_id, publishes entry and ack", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("cu1"))
      assert_receive {:fake, {:send_message, "cu1", _card}}

      assert {:ok, %{"msg_id" => "m1"}} =
               Runtime.deliver_custom(rt, "cu1", %{
                 "msg_id" => "m1",
                 "customType" => "polianka.notice",
                 "content" => "fyi",
                 "triggerTurn" => false
               })

      assert_receive {:fake,
                      {:request, "cu1", %{req: "send_message", content: "[polianka.notice] fyi", no_reply: true}}}

      assert_receive {:pub, "cu1", _,
                      %{"type" => "custom", "payload" => %{"id" => "m1", "custom_type" => "polianka.notice"} = p}}

      assert [%{"entry_id" => "c_m1", "kind" => "custom", "custom_type" => "polianka.notice", "text" => "fyi"}] =
               Polianka.EdgeLink.Native.entries(%{"type" => "custom", "id" => "x", "payload" => p})

      assert_receive {:pub, "cu1", _,
                      %{"type" => "input.delivered", "payload" => %{"msg_id" => "m1", "how" => "no_reply"}}}

      assert {:ok, %{"dup" => true}} = Runtime.deliver_custom(rt, "cu1", %{"msg_id" => "m1", "content" => "fyi"})
      refute_receive {:fake, {:request, "cu1", %{req: "send_message"}}}, 100
      assert {:ok, _} = Runtime.deliver_custom(rt, "cu1", %{"msg_id" => "m2", "customType" => "r", "content" => "go"})
      assert_receive {:fake, {:request, "cu1", %{req: "soft_interrupt", content: "[r] go"}}}
    end
  end

  describe "C51 handoff" do
    test "now -> prep, note -> clear + kickoff + session.handoff; after_task waits for turn end; never rejects", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("ho1"))
      assert_receive {:fake, {:send_message, "ho1", _}}
      assert %{"handoff" => "preparing"} = Runtime.handle(rt, %{"op" => "handoff", "session" => "ho1", "when" => "now"})
      assert_receive {:fake, {_, "ho1", _prep}}

      assert %{"error" => _} =
               Runtime.handle(rt, %{"op" => "handoff_note", "session" => "ho1", "note" => "## Takeaway"})

      assert %{"handoff" => "idle"} =
               Runtime.handle(rt, %{
                 "op" => "handoff_note",
                 "session" => "ho1",
                 "note" => "## Takeaway\nx\n## State\ny\n## Next steps\n1. do z\n## Open loops\n- none"
               })

      assert_receive {:fake, {:request, "ho1", %{req: "clear"}}}
      assert_receive {:fake, {:send_message, "ho1", kick}}
      assert kick =~ "after handoff #1" and kick =~ "Start with: 1. do z"

      assert_receive {:pub, "ho1", _,
                      %{
                        "type" => "session.handoff",
                        "payload" => %{"outcome" => "done", "k" => 1, "quality" => "agent"}
                      }}

      assert %{"handoff" => "deferred"} =
               Runtime.handle(rt, %{"op" => "handoff", "session" => "ho1", "when" => "after_task"})

      Router.cast(rt, {:sid, "ho1"}, {:turn_ended, "ho1"})
      assert_receive {:fake, {_, "ho1", _prep2}}
      Router.cast(rt, {:sid, "ho1"}, {:turn_ended, "ho1"})
      Router.cast(rt, {:sid, "ho1"}, {:turn_ended, "ho1"})
      assert_receive {:pub, "ho1", _, %{"type" => "session.handoff", "payload" => %{"k" => 2, "quality" => "fallback"}}}
      assert %{"accepted" => true} = Runtime.handle(rt, %{"op" => "handoff", "session" => "ho1", "when" => "never"})
      assert_receive {:pub, "ho1", _, %{"type" => "session.handoff", "payload" => %{"outcome" => "rejected"}}}
    end
  end

  test "action logs go under dev/topics/<topic>, never the checkout root" do
    repo = Path.join(System.tmp_dir!(), "pe-devdir-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(repo) end)
    File.mkdir_p!(repo)
    assert Polianka.Edge.Runtime.host_dev_dir(repo, %{}) == Path.join([repo, ".pi", "dev"])
    File.mkdir_p!(Path.join([repo, "dev", "topics", "jcode"]))
    assert Polianka.Edge.Runtime.host_dev_dir(repo, %{}) == Path.join([repo, "dev", "topics", "jcode"])
    File.mkdir_p!(Path.join([repo, "dev", "topics", "other"]))
    assert Polianka.Edge.Runtime.host_dev_dir(repo, %{"slug" => "other"}) == Path.join([repo, "dev", "topics", "other"])
    assert Polianka.Edge.Runtime.host_dev_dir(repo, %{}) == Path.join([repo, ".pi", "dev"])
  end

  # live bug (s_01M7ZQZ…): an adopted child (own home + run dir from the retired TS hand-over) whose access request
  # core auto-allowed inside the project roots (Tools.auto_access) never got the access nor a relaunch
  test "an adopted child's project-root auto answer sets its access and relaunches its stale daemon at once",
       c do
    me = self()
    base = Path.join(c.root, "adopted")
    mh = Path.join(base, "mhome")
    ch = Path.join([mh, "sessions", "polianka", "ad1", "jcode", "home"])
    crun = Path.join(base, "crun")
    cwd = Path.join(base, "repo")
    for d <- [mh, ch, crun, cwd], do: File.mkdir_p!(d)

    stale = fn opts ->
      send(me, {:stale_opts, opts[:id], opts})
      w = get_in(opts, [:sandbox, :access, "write"]) || []
      if opts[:id] == "ad1" and Enum.any?(w, &String.ends_with?(&1, "/out")), do: "rw [\"#{Path.join(cwd, "out")}\"]"
    end

    Application.put_env(:polianka, :sandbox, true)

    on_exit(fn ->
      Application.delete_env(:polianka, :sandbox)
    end)

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        root_watch_ms: 0,
        session: Polianka.Edge.RuntimeTest.BusySession,
        stale_fun: stale,
        reap: fn run -> send(me, {:reap, run}) end,
        legacy: [
          %{
            "session" => "m1",
            "topic" => "t1",
            "role" => "manager",
            "home" => mh,
            "run" => Path.join(base, "mrun"),
            "cwd" => cwd,
            "name" => "manager"
          },
          %{
            "session" => "ad1",
            "topic" => "t1",
            "role" => "worker",
            "home" => ch,
            "run" => crun,
            "cwd" => cwd,
            "name" => "w",
            "status" => "live",
            "access" => %{"write" => ["src/**"], "cwd" => cwd}
          }
        ]
      )

    o =
      Enum.find_value(1..5, fn _ ->
        receive do
          {:start, x} -> if x[:id] == "ad1", do: x
        after
          2000 -> :none
        end
      end)

    assert o[:home] == ch and o[:run] == crun
    # before the grant: a respec candidate with its own run dir, nothing stale.
    # Only a "live" child is a candidate (one still launching has no sandbox.json yet), so wait for it.
    wait_status(rt, "ad1", "live", 300)
    Runtime.tick(rt)
    assert_receive {:stale_opts, "ad1", so}, 15_000
    assert so[:run] == crun and so[:respec] == true
    prop = %{"write" => ["src/**", Path.join(cwd, "out")], "cwd" => cwd}

    rec = %{
      "id" => "a_auto",
      "session" => "ad1",
      "irreversible_class" => "access",
      "access" => %{
        "op" => "request",
        "session" => "ad1",
        "session_name" => "w",
        "proposed" => prop,
        "lines" => ["+ write out"]
      }
    }

    by = Polianka.ProjectRoots.auto_by()
    # exactly what core's Tools.auto_access sends
    r =
      Runtime.handle(rt, %{
        "op" => "answer_ask",
        "session" => "ad1",
        "topic" => "t1",
        "ask" => "a_auto",
        "option" => "allow",
        "args" => %{"actor" => by, "via" => "project_root", "ask_record" => rec}
      })

    refute match?(%{"error" => _}, r), inspect(r)
    assert eventually(fn -> get_in(Runtime.sessions(rt), ["ad1", "access", "write"]) == prop["write"] end)
    # the answered request restarts the busy child at once, into its own run dir with the new write
    assert_receive {:stop, "ad1"}, 15_000
    assert_receive {:reap, ^crun}, 15_000

    o2 =
      Enum.find_value(1..5, fn _ ->
        receive do
          {:start, x} -> if x[:id] == "ad1", do: x
        after
          2000 -> :none
        end
      end)

    assert o2[:run] == crun
    assert Path.join(cwd, "out") in get_in(o2, [:sandbox, :access, "write"])
  end

  test "respec tick: building a child's sandbox spec never blocks the runtime, one check at a time", c do
    me = self()

    build = fn s ->
      send(me, {:respec_build, s["id"]})
      if s["id"] == "slow1", do: Process.sleep(1_500)
      nil
    end

    {_, rt} =
      start(c, restart_poll_ms: 10, root_watch_ms: 0, respec_opts: build, reap: fn run -> send(me, {:reap, run}) end)

    Runtime.handle(rt, spawn_cmd("slow1"))
    assert_receive {:start, _}, 15_000
    wait_status(rt, "slow1", "live")
    Runtime.tick(rt)
    assert_receive {:respec_build, "slow1"}, 15_000
    # the runtime answers at once while the slow spec build runs in its task
    {us, _} = :timer.tc(fn -> Runtime.topic_state(rt, "t1") end)
    assert us < 500_000
    # a second tick while that check is in flight starts no second check
    Runtime.tick(rt)
    refute_receive {:respec_build, "slow1"}, 1_000
  end

  test "B168: a respec check that never reports back is given up on after its deadline", c do
    me = self()
    {:ok, n} = Agent.start_link(fn -> 0 end)

    build = fn s ->
      k = Agent.get_and_update(n, &{&1 + 1, &1 + 1})
      send(me, {:respec_build, s["id"], k})
      # the first check hangs for good, as a task stuck on a dead NFS mount would
      if k == 1, do: Process.sleep(:infinity)
      nil
    end

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        root_watch_ms: 0,
        respec_opts: build,
        respec_every_ms: 1,
        respec_deadline_ms: 300,
        reap: fn run -> send(me, {:reap, run}) end
      )

    Runtime.handle(rt, spawn_cmd("hung1"))
    assert_receive {:start, _}, 15_000
    wait_status(rt, "hung1", "live")
    Runtime.tick(rt)
    assert_receive {:respec_build, "hung1", 1}, 15_000
    Process.sleep(450)
    Runtime.tick(rt)
    assert_receive {:respec_build, "hung1", 2}, 15_000
  end

  test "B168: a respec claim made before busy_at existed counts as expired", c do
    me = self()
    {:ok, n} = Agent.start_link(fn -> 0 end)

    build = fn s ->
      k = Agent.get_and_update(n, &{&1 + 1, &1 + 1})
      send(me, {:respec_build, s["id"], k})
      if k == 1, do: Process.sleep(:infinity)
      nil
    end

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        root_watch_ms: 0,
        respec_opts: build,
        respec_every_ms: 1,
        respec_deadline_ms: 600_000,
        reap: fn run -> send(me, {:reap, run}) end
      )

    Runtime.handle(rt, spawn_cmd("old1"))
    assert_receive {:start, _}, 15_000
    wait_status(rt, "old1", "live")
    Runtime.tick(rt)
    assert_receive {:respec_build, "old1", 1}, 15_000
    :sys.replace_state(TopicEdge.whereis(rt, "t1"), fn st -> put_in(st.respec, Map.delete(st.respec, :busy_at)) end)
    Runtime.tick(rt)
    assert_receive {:respec_build, "old1", 2}, 15_000
  end

  test "B186: a duplicate access-restart message does not release held deploy actions again", c do
    me = self()

    {_, rt} =
      start(c, root_watch_ms: 0, hold_actions: fn topic, on? -> send(me, {:hold, topic, on?}) end)

    Runtime.handle(rt, %{"op" => "spawn", "session" => "m1", "topic" => "t1", "role" => "manager"})
    assert_receive {:start, _}, 15_000
    wait_status(rt, "m1", "live")
    # no relaunch is pending (the first waiter already did it): a late duplicate message changes nothing for the hold
    send(TopicEdge.whereis(rt, "t1"), {:access_restart, "m1"})
    Runtime.tick(rt)
    refute_receive {:hold, _, _}, 300
  end

  test "access-v2-fix: a stale-sandbox relaunch never kills busy sessions; 5 busy sessions keep running until idle",
       c do
    me = self()
    :persistent_term.put({FakeSession, :status}, :working)
    :persistent_term.put({FakeSession, :bg}, [])

    on_exit(fn ->
      :persistent_term.erase({FakeSession, :status})
      :persistent_term.erase({FakeSession, :bg})
    end)

    stale = fn opts -> if String.starts_with?(to_string(opts[:id]), "busy"), do: "rw differs" end

    {_, rt} =
      start(c,
        restart_poll_ms: 10,
        root_watch_ms: 0,
        stale_fun: stale,
        reap: fn run -> send(me, {:reap, run}) end,
        restart_wait_ms: 1
      )

    ids = for i <- 1..5, do: "busy#{i}"
    for id <- ids, do: Runtime.handle(rt, spawn_cmd(id))
    for _ <- ids, do: assert_receive({:start, _}, 2000)
    # only "live" sessions are respec candidates, so wait until every launch has finished
    for id <- ids, do: wait_status(rt, id, "live", 300)
    # the 30 s root-watch re-check, several times, plus a grant nobody asked for on one of them
    for _ <- 1..3,
        do:
          (
            Runtime.tick(rt)
            Process.sleep(30)
          )

    Runtime.handle(rt, %{"op" => "set_access", "args" => %{"node" => "busy1", "access" => %{"network" => "on"}}})

    killed =
      Enum.count(ids, fn id ->
        receive do
          {:stop, ^id} -> true
        after
          400 -> false
        end
      end)

    assert killed == 0
    assert Enum.all?(ids, &(Runtime.sessions(rt)[&1]["access_pending_restart"] == true))
    # background tasks also count as busy: an idle turn with a running job still waits
    :persistent_term.put({FakeSession, :bg}, [%{"id" => "job"}])
    :persistent_term.put({FakeSession, :status}, :idle)
    refute_receive {:stop, _}, 300
    # once idle, each relaunches exactly once
    :persistent_term.put({FakeSession, :bg}, [])

    stopped =
      for _ <- ids,
          do:
            (
              assert_receive({:stop, id}, 10_000)
              id
            )

    assert Enum.sort(stopped) == ids
    refute_receive {:stop, _}, 200
  end

  test "the project-root auto answer is accepted only with actor auto and via project_root", c do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("pr1"))
    assert_receive {:start, _}, 15_000
    rec = %{"irreversible_class" => "access"}

    assert %{"error" => "refused: access_needs_lili"} =
             Runtime.handle(rt, %{
               "op" => "answer_ask",
               "session" => "pr1",
               "ask" => "x1",
               "option" => "allow",
               "args" => %{"actor" => Polianka.ProjectRoots.auto_by(), "via" => "web", "ask_record" => rec}
             })

    assert %{"error" => "refused: access_needs_lili"} =
             Runtime.handle(rt, %{
               "op" => "answer_ask",
               "session" => "pr1",
               "ask" => "x2",
               "option" => "allow",
               "args" => %{"actor" => "manager", "via" => "project_root", "ask_record" => rec}
             })

    refute match?(
             %{"error" => _},
             Runtime.handle(rt, %{
               "op" => "answer_ask",
               "session" => "pr1",
               "ask" => "x3",
               "option" => "allow",
               "args" => %{"actor" => Polianka.ProjectRoots.auto_by(), "via" => "project_root", "ask_record" => rec}
             })
           )
  end

  describe "trace: Lili's direct message to a child reaches the topic manager" do
    test "the manager gets a muted trace row and a passive note, and is not woken", c do
      rt = trace_setup(c)
      Runtime.turn_started(rt, "m1")
      Runtime.handle(rt, trace_prompt("s1", "c9", "use the v2 schema"))

      assert_receive {:pub, "m1", "t1",
                      %{
                        "type" => "custom",
                        "payload" => %{
                          "custom_type" => "polianka.trace",
                          "id" => "tr_c9",
                          "text" => text,
                          "ref" => "s1"
                        }
                      }}

      assert text == ~s(trace: Lili → calib-fix "use the v2 schema" [c9])
      assert %{"notes" => notes} = Runtime.sessions(rt)["m1"]
      assert %{"kind" => "trace", "text" => ^text} = List.last(notes)
      refute_receive {:fake, {:send_message, "m1", _}}, 100
    end

    test "an idle manager gets the trace as a no-reply message", c do
      rt = trace_setup(c)
      Runtime.handle(rt, trace_prompt("s1", "c14", "ship it"))
      assert_receive {:fake, {:request, "m1", %{req: "send_message", no_reply: true, content: content}}}, 15_000
      assert content =~ ~s(trace: Lili → calib-fix "ship it" [c14])
    end

    test "a replayed command adds no second trace", c do
      rt = trace_setup(c)
      Runtime.turn_started(rt, "m1")
      Runtime.handle(rt, trace_prompt("s1", "c15", "same text"))
      assert_receive {:pub, "m1", "t1", %{"type" => "custom", "payload" => %{"id" => "tr_c15"}}}
      Runtime.handle(rt, trace_prompt("s1", "c15", "same text"))
      refute_receive {:pub, "m1", "t1", %{"type" => "custom", "payload" => %{"custom_type" => "polianka.trace"}}}, 100
      assert 1 == Enum.count(Runtime.sessions(rt)["m1"]["notes"], &(&1["kind"] == "trace"))
    end

    test "the manager's own messages and hub-written texts make no trace", c do
      rt = trace_setup(c)
      Runtime.turn_started(rt, "m1")
      Runtime.handle(rt, trace_prompt("m1", "c16", "plan next"))
      Runtime.handle(rt, trace_prompt("s1", "c17", "[polianka] hub text"))
      Runtime.handle(rt, trace_prompt("s1", "c18", "Resume your task."))
      refute_receive {:pub, _, "t1", %{"type" => "custom", "payload" => %{"custom_type" => "polianka.trace"}}}, 100
    end

    test "a long message is cut to 200 characters in the trace", c do
      rt = trace_setup(c)
      Runtime.handle(rt, trace_prompt("s1", "c19", String.duplicate("word ", 80)))
      assert_receive {:pub, "m1", "t1", %{"type" => "custom", "payload" => %{"text" => text}}}, 15_000
      said = text |> String.replace_prefix(~s(trace: Lili → calib-fix "), "") |> String.replace_suffix(~s(" [c19]), "")
      assert String.length(said) == 201
      assert String.ends_with?(said, "…")
    end
  end

  defp trace_setup(c) do
    {_, rt} = start(c)
    Runtime.handle(rt, spawn_cmd("m1", %{"role" => "manager", "name" => "mgr", "spawn" => nil}))
    Runtime.handle(rt, spawn_cmd("s1", %{"name" => "calib-fix"}))
    assert_receive {:fake, {:send_message, "s1", _}}, 15_000
    Process.sleep(20)
    rt
  end

  defp trace_prompt(sid, cid, text),
    do: %{
      "op" => "rpc",
      "session" => sid,
      "actor" => "human",
      "via" => "web",
      "id" => cid,
      "rpc" => %{"type" => "prompt", "message" => text}
    }

  defp eventually(f, n \\ 100) do
    cond do
      f.() ->
        true

      n == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(f, n - 1)
    end
  end

  test "boot drops the retired runtime flags and locks, and keeps every topic Elixir-run", c do
    root = c.opts[:root]
    File.mkdir_p!(root)
    db = Polianka.EdgeStore.open(Path.join(root, "runtime.db"))
    :ok = Polianka.EdgeStore.kv_put(db, "runtimes", %{"t1" => "ts", "t2" => "elixir"})
    :ok = Polianka.EdgeStore.kv_put(db, "locks", %{"t1" => %{"path" => "/x", "gen" => "g"}})
    Polianka.EdgeStore.close(db)
    log = ExUnit.CaptureLog.capture_log(fn -> start(c) end)
    assert log =~ "t1=ts"
    refute log =~ "t2=elixir"
    assert %{"session" => "k1"} = Runtime.handle(c.opts[:name], spawn_cmd("k1"))
    st = Runtime.topic_state(c.opts[:name], "t1")
    refute Map.has_key?(st, :runtimes)
    refute Map.has_key?(st, :locks)
    assert Polianka.EdgeStore.kv_get(st.db, "runtimes") == %{}
    assert Polianka.EdgeStore.kv_get(st.db, "locks") == %{}
  end

  test "a legacy manager row keeps its own home for children (legacy_home_layout)", c do
    base = Path.join(c.root, "legacy")
    mh = Path.join(base, "mh")
    File.mkdir_p!(mh)

    {_, rt} =
      start(c,
        legacy: [
          %{
            "session" => "m1",
            "topic" => "t1",
            "role" => "manager",
            "home" => mh,
            "run" => Path.join(base, "mrun"),
            "cwd" => base,
            "name" => "manager"
          }
        ]
      )

    Runtime.handle(rt, spawn_cmd("k1"))

    o =
      Enum.find_value(1..5, fn _ ->
        receive do
          {:start, x} -> if x[:id] == "k1", do: x
        after
          2000 -> :none
        end
      end)

    assert o[:home] == Path.join([mh, "sessions", "polianka", "k1", "jcode", "home"])
  end

  describe "delivery contracts through the runtime (every topic runs in its TopicEdge)" do
    test "C1/C7 prompt once, command reply within 5 s", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("s1", %{"spawn" => nil}))
      assert_receive {:start, _}

      {us, r} =
        :timer.tc(fn ->
          Runtime.handle(rt, %{
            "op" => "set_autonomy",
            "session" => "s1",
            "topic" => "t1",
            "args" => %{"node" => "s1", "level" => "ask"}
          })
        end)

      assert %{"effective" => "ask"} = r
      assert us < 5_000_000

      assert %{"accepted" => true} =
               Runtime.handle(rt, %{"op" => "rpc", "session" => "s1", "rpc" => %{"type" => "prompt", "message" => "hi"}})

      assert_receive {:fake, {:send_message, "s1", "hi"}}
      refute_receive {:fake, {:send_message, "s1", "hi"}}, 100
      # the topic's edge was started by the first routed command
      assert TopicEdge.whereis(rt, "t1") != nil
    end

    test "C6 a message to a gone session reaches nothing and the runtime stays up", c do
      {pid, rt} = start(c, session: GoneSession)
      Runtime.handle(rt, spawn_cmd("g1", %{"spawn" => nil}))
      assert_receive {:start, _}
      Runtime.handle(rt, %{"op" => "send", "session" => "g1", "actor" => "human", "type" => "prompt", "message" => "x"})
      assert Process.alive?(pid)
      assert is_map(Runtime.sessions(rt))
    end

    test "boot: the runtime comes up and answers", c do
      {pid, rt} = start(c)
      assert Process.alive?(pid)
      assert is_map(Runtime.sessions(rt))
      Runtime.handle(rt, spawn_cmd("b1", %{"spawn" => nil}))
      assert_receive {:start, _}
      assert Map.has_key?(Runtime.sessions(rt), "b1")
    end

    # replay: the input sequence of a read-only copy of core.db (137 sessions, 1314 input.received events, text scrubbed
    # to "x" by a one-off extract into test/edge/fixtures/core_inputs.jsonl) goes through the runtime as send commands
    @tag :replay
    test "replay: core.db copy inputs are all accepted", c do
      path = System.get_env("POLIANKA_REPLAY_INPUTS", Path.join(__DIR__, "fixtures/core_inputs.jsonl"))
      {_, rt} = start(c)
      inputs = path |> File.stream!() |> Enum.map(&JSON.decode!/1)

      for i <- inputs |> Enum.map(& &1["i"]) |> Enum.uniq(),
          do: Runtime.handle(rt, spawn_cmd("r#{i}", %{"spawn" => nil}))

      results =
        for %{"i" => i, "actor" => a} <- inputs,
            do:
              Runtime.handle(rt, %{
                "op" => "send",
                "session" => "r#{i}",
                "topic" => "t1",
                "actor" => a || "human",
                "type" => "prompt",
                "message" => "x"
              })

      accepted = Enum.count(results, &match?(%{"accepted" => true}, &1))
      IO.puts("replay: #{length(results)} inputs, #{accepted} accepted")
      assert accepted == length(results)
    end

    # the same replay straight from a read-only (immutable) byte copy of core.db with the REAL topics and node ids: every
    # input of the 137 sessions goes through the router into its topic's edge, in the original order, one edge per topic
    @tag :replay
    test "replay: core.db copy inputs keep their topics and order across topic edges", c do
      path = System.get_env("POLIANKA_CORE_DB_COPY", "/tmp/s19/core-copy.db")
      File.exists?(path) || flunk("copy core.db (never the live file) to #{path} or set POLIANKA_CORE_DB_COPY")
      refute path =~ "var/data", "never the live directory"
      {:ok, db} = Exqlite.Sqlite3.open("file:#{path}?mode=ro&immutable=1")

      {:ok, st} =
        Exqlite.Sqlite3.prepare(
          db,
          "SELECT topic, node, json_extract(payload, '$.actor') FROM events WHERE type = 'input.received' ORDER BY rowid"
        )

      {:ok, rows} = Exqlite.Sqlite3.fetch_all(db, st)
      Exqlite.Sqlite3.release(db, st)
      Exqlite.Sqlite3.close(db)
      assert length(rows) > 1000

      {_, rt} = start(c)
      topics = rows |> Enum.map(fn [t, _, _] -> t end) |> Enum.uniq()
      sessions = rows |> Enum.map(fn [t, n, _] -> {n, t} end) |> Enum.uniq()
      for {n, t} <- sessions, do: Runtime.handle(rt, spawn_cmd(n, %{"topic" => t, "spawn" => nil}))

      accepted =
        for {[t, n, a], k} <- Enum.with_index(rows),
            reduce: 0 do
          acc ->
            r =
              Runtime.handle(rt, %{
                "op" => "send",
                "session" => n,
                "topic" => t,
                "actor" => a || "human",
                "type" => "prompt",
                "message" => "m#{k}"
              })

            if match?(%{"accepted" => true}, r), do: acc + 1, else: acc
        end

      IO.puts(
        "replay (real topics): #{length(rows)} inputs, #{accepted} accepted, #{length(topics)} topics, #{length(sessions)} sessions"
      )

      assert accepted == length(rows)
      for t <- topics, do: assert(is_pid(TopicEdge.whereis(rt, t)), "no edge for #{t}")
      assert map_size(Runtime.sessions(rt)) == length(sessions)
    end

    test "load: 300 routed commands answer with p99 under 200 ms", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("l1", %{"spawn" => nil}))
      assert_receive {:start, _}
      cmd = %{"op" => "set_autonomy", "session" => "l1", "topic" => "t1", "args" => %{"node" => "l1", "level" => "ask"}}
      us = for _ <- 1..300, do: elem(:timer.tc(fn -> Runtime.handle(rt, cmd) end), 0)
      p99 = us |> Enum.sort() |> Enum.at(296)
      assert p99 < 200_000, "p99 #{p99} us"
    end

    test "isolation: topic A's edge blocked for 10 s does not delay topic B's commands", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("ia", %{"topic" => "ta"}))
      Runtime.handle(rt, spawn_cmd("ib", %{"topic" => "tb"}))
      assert_receive {:start, _}
      assert_receive {:start, _}
      blocker = Task.async(fn -> TopicEdge.run_in(rt, "ta", fn -> Process.sleep(10_000) end, 15_000) end)
      Process.sleep(50)
      send_b = %{"op" => "rpc", "session" => "ib", "topic" => "tb", "rpc" => %{"type" => "prompt", "message" => "hi b"}}
      {us, r} = :timer.tc(fn -> Runtime.handle(rt, send_b) end)
      assert %{"accepted" => true} = r
      assert us < 200_000, "B waited #{us} us"
      assert_receive {:fake, {:send_message, "ib", "hi b"}}, 200
      Task.shutdown(blocker, :brutal_kill)
    end

    test "crash: a topic edge that dies restarts alone, keeps its sessions, and other topics never notice", c do
      {_, rt} = start(c)
      Runtime.handle(rt, spawn_cmd("ca", %{"topic" => "ta"}))
      Runtime.handle(rt, spawn_cmd("cb", %{"topic" => "tb"}))
      assert_receive {:start, _}
      assert_receive {:start, _}
      # a launch still in flight dies with its edge and the prompt below would be held forever: kill a live edge
      wait_status(rt, "ca", "live", 300)
      wait_status(rt, "cb", "live", 300)
      a = TopicEdge.whereis(rt, "ta")
      b = TopicEdge.whereis(rt, "tb")
      ref = Process.monitor(a)
      Process.exit(a, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
      send_b = %{"op" => "rpc", "session" => "cb", "topic" => "tb", "rpc" => %{"type" => "prompt", "message" => "hi b"}}
      assert %{"accepted" => true} = Runtime.handle(rt, send_b)
      assert TopicEdge.whereis(rt, "tb") == b
      send_a = %{"op" => "rpc", "session" => "ca", "topic" => "ta", "rpc" => %{"type" => "prompt", "message" => "hi a"}}
      assert %{"accepted" => true} = Runtime.handle(rt, send_a)
      # the dead edge restarts and reattaches its session before the send lands: bound by load, not by a budget
      assert_receive {:fake, {:send_message, "ca", "hi a"}}, 15_000
      assert TopicEdge.whereis(rt, "ta") != a
      assert Map.has_key?(Runtime.sessions(rt), "ca")
    end

    test "boot: every topic with rows gets its edge, sessions are reattached, at most 4 roots start at once", c do
      counters = :counters.new(2, [])

      start_root = fn _opts ->
        :counters.add(counters, 1, 1)
        :counters.put(counters, 2, max(:counters.get(counters, 2), :counters.get(counters, 1)))
        Process.sleep(150)
        :counters.sub(counters, 1, 1)
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end

      rows =
        for n <- 1..6, kind <- ~w(manager worker) do
          %{
            "session" => "#{kind}#{n}",
            "topic" => "bt#{n}",
            "role" => kind,
            "name" => kind,
            "status" => "live",
            "cwd" => c.root,
            "adopted" => false
          }
        end

      {_, rt} =
        start(c,
          legacy: rows,
          topics: Enum.map(1..6, &"bt#{&1}"),
          root_start: start_root,
          hosts: false,
          boot_opts: [every_ms: 1, batch: 12]
        )

      for _ <- 1..12, do: assert_receive({:start, _}, 10_000)
      for n <- 1..6, do: assert(is_pid(TopicEdge.whereis(rt, "bt#{n}")))
      assert map_size(Runtime.sessions(rt)) == 12
      peak = :counters.get(counters, 2)
      assert peak in 2..4, "root starts overlapped #{peak} at a time"
    end

    test "boot: 3 topics with a root and 2 children each, every root starts before its topic's children", c do
      me = self()

      start_root = fn opts ->
        send(me, {:order, {:root, opts[:topic]}})
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end

      start_child = fn o ->
        send(me, {:order, {:child, o[:id]}})
        send(me, {:start, o})
        {:ok, self()}
      end

      rows =
        for n <- 1..3, {kind, id} <- [{"manager", "m#{n}"}, {"worker", "w#{n}a"}, {"worker", "w#{n}b"}] do
          %{
            "session" => id,
            "topic" => "ot#{n}",
            "role" => kind,
            "name" => kind,
            "status" => "live",
            "cwd" => c.root,
            "adopted" => false
          }
        end

      {_, rt} =
        start(c,
          legacy: rows,
          topics: ["ot1", "ot2", "ot3"],
          root_start: start_root,
          start: start_child,
          hosts: false,
          boot_opts: [every_ms: 1, batch: 12]
        )

      order =
        for _ <- 1..12 do
          assert_receive {:order, e}, 10_000
          e
        end

      for n <- 1..3, do: assert(is_pid(TopicEdge.whereis(rt, "ot#{n}")))

      for n <- 1..3 do
        root_at = Enum.find_index(order, &(&1 == {:root, "ot#{n}"}))
        assert root_at, "no root for ot#{n}"

        for w <- ["w#{n}a", "w#{n}b"] do
          assert root_at < Enum.find_index(order, &(&1 == {:child, w})),
                 "root of ot#{n} started after #{w}: #{inspect(order)}"
        end
      end
    end

    @tag :bench
    test "load: 30 sessions in 6 topics, 5 commands each, concurrent, p99 under 200 ms", c do
      {_, rt} = start(c)
      sids = for t <- 1..6, n <- 1..5, do: {"ld#{t}-#{n}", "lt#{t}"}
      for {sid, topic} <- sids, do: Runtime.handle(rt, spawn_cmd(sid, %{"topic" => topic}))

      us =
        sids
        |> Task.async_stream(
          fn {sid, topic} ->
            for k <- 1..5 do
              cmd = %{
                "op" => "set_autonomy",
                "session" => sid,
                "topic" => topic,
                "args" => %{"node" => sid, "level" => if(rem(k, 2) == 0, do: "ask", else: "auto")}
              }

              elem(:timer.tc(fn -> Runtime.handle(rt, cmd) end), 0)
            end
          end,
          max_concurrency: 30,
          timeout: 30_000
        )
        |> Enum.flat_map(fn {:ok, l} -> l end)

      assert length(us) == 150
      p99 = us |> Enum.sort() |> Enum.at(148)
      IO.puts("bench runtime load: p99 #{div(p99, 1000)} ms over #{length(us)} commands")
      assert p99 < 200_000, "p99 #{p99} us"
    end

    test "the tick process sends its message to the target and stops with it" do
      {:ok, t} = Tick.Server.start(self(), :hello, 10)
      assert_receive :hello, 15_000
      assert_receive :hello, 15_000
      assert :ignore = Tick.Server.start(self(), :never, 0)
      Process.unlink(t)
      assert Process.alive?(t)
    end
  end
end
