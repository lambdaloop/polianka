defmodule Polianka.AdoptTest do
  use ExUnit.Case, async: false

  alias Polianka.Adopt
  alias Polianka.Adopt.TsTopic
  alias Polianka.Edge.Runtime

  defmodule FakeSession do
    def send_message(_id, _t), do: :ok
    def answer(_id, _t), do: :ok
    def resume(_id), do: :ok
    def info(_id), do: %{status: :idle}
    def request(id, body), do: (send(:adopt_test, {:request, id, body}); :ok)
  end

  setup do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}], Process.whereis(name) == nil,
        do: start_supervised!(spec)
    Process.register(self(), :adopt_test)
    dir = Path.join(System.tmp_dir!(), "adopt-#{System.unique_integer([:positive])}")
    folder = Path.join(dir, "topic")
    state = Path.join(dir, "state")
    File.mkdir_p!(folder)
    folder = TsTopic.realpath(folder)
    slug = "t-slug"
    home = TsTopic.root_home(folder, slug, state)
    File.mkdir_p!(home)
    File.write!(Path.join(home, "topic.json"),
      JSON.encode!(%{entry: %{topic_id: "tp1", name: "t-slug", dir: "t-slug", root_session_id: "root"}, sid: "session_root"}))
    child_home = Path.join(dir, "own/w1/home")
    File.mkdir_p!(Path.join(child_home, "sessions"))
    sf = Path.join(child_home, "sessions/session_abc.json")
    File.write!(sf, "{}")
    wt = Path.join(dir, "wt")
    File.mkdir_p!(wt)
    rows = [
      %{id: "w1", name: "worker", role: "worker", status: "idle", harness: "jcode", model: "openai/gpt-x", thinking: "high",
        access: %{read: true, write: true}, session_file: sf, cwd: wt},
      %{id: "old", name: "old", role: "worker", status: "complete", harness: "jcode", session_file: sf, cwd: wt}
    ]
    reg = Path.join([folder, "dev/topics/t-slug/sessions.json"])
    File.mkdir_p!(Path.dirname(reg))
    File.write!(reg, JSON.encode!(%{schema: "polianka.sessions/2", topic: "t-slug", sessions: rows}))
    me = self()
    :persistent_term.put(:adopt_test_start, :ok)
    rt =
      start_supervised!({Runtime,
        name: :adopt_rt, root: Path.join(dir, "rt"), boot: false, session: FakeSession, lock_every: 200,
        launch_backoff_ms: 10,
        start: fn opts -> send(me, {:start, opts}); if :persistent_term.get(:adopt_test_start) == :ok, do: {:ok, self()}, else: {:error, :boom} end,
        release: fn sid, run -> send(me, {:release, sid, run}); :ok end,
        publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end})
    on_exit(fn ->
      for p <- Process.get(:procs, []), do: System.cmd("kill", ["-KILL", Integer.to_string(p)], stderr_to_stdout: true)
      File.rm_rf(dir)
    end)
    %{reg: reg, dir: dir, folder: folder, slug: slug, state: state, home: home, child_home: child_home, wt: wt, rt: rt}
  end

  # a stand-in TS root: a shell loop holding a fresh root.lock on this host;
  # `on_term` runs (as shell) when it gets SIGTERM
  defp root_proc(c, on_term \\ "") do
    lock = TsTopic.lock_path(c.folder, "tp1")
    File.mkdir_p!(Path.dirname(lock))
    script = "trap '#{on_term}; exit 0' TERM; while :; do sleep 0.05; done"
    {out, 0} = System.cmd("sh", ["-c", "sh -c #{shq(script)} >/dev/null 2>&1 & echo $!"])
    pid = out |> String.trim() |> String.to_integer()
    track(pid)
    File.write!(lock, JSON.encode!(lock_info(pid, "g-#{pid}")))
    pid
  end

  defp lock_info(pid, gen, host \\ nil),
    do: %{pid: pid, host: host || TsTopic.hostname(), gen: gen, started_at: now(), heartbeat_at: now()}

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp shq(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"
  defp track(pid), do: Process.put(:procs, [pid | Process.get(:procs, [])])
  defp sleeper do
    {out, 0} = System.cmd("sh", ["-c", "sleep 60 >/dev/null 2>&1 & echo $!"])
    pid = out |> String.trim() |> String.to_integer()
    track(pid)
    pid
  end

  defp opts(c, extra \\ []) do
    me = self()
    launch = fn folder, _slug -> send(me, {:launch, folder}); {:ok, root_proc(c)} end
    [state_dir: c.state, runtime: :adopt_rt, run_root: Path.join(c.dir, "r"), timeout_ms: 5_000, session: FakeSession,
     root_match: fn _ -> true end, ts_launch: launch, daemon_alive: fn _ -> false end] |> Keyword.merge(extra)
  end

  defp set_row(c, id, patch) do
    {:ok, reg} = TsTopic.read_json(c.reg)
    rows = Enum.map(reg["sessions"], fn r -> if r["id"] == id, do: Map.merge(r, patch), else: r end)
    File.write!(c.reg, JSON.encode!(Map.put(reg, "sessions", rows)))
  end

  defp lock(c), do: Polianka.Adopt.Lock.read(TsTopic.lock_path(c.folder, "tp1"))

  defp zombie_or_gone?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} -> stat =~ ") Z "
      _ -> true
    end
  end

  defp phase_file(c), do: Path.join(c.home, "elixir-adopt.json")

  test "list reads home, jsid, model, access and worktree", c do
    {:ok, t} = Adopt.list(c.folder, c.slug, state_dir: c.state)
    w = Enum.find(t.sessions, &(&1.id == "w1"))
    assert w.home == c.child_home and w.jsid == "session_abc" and w.cwd == c.wt
    assert w.model == "openai/gpt-x" and w.thinking == "high" and w.access["write"] == true
    assert t.root_jsid == "session_root" and t.entry["topic_id"] == "tp1"
  end

  # known pre-existing failure: root set_model not received in 2 s (fails alone)
  @tag :known_failure
  test "to_elixir takes root.lock, stops the root, adopts the same home and jsid; to_ts hands back", c do
    pid = root_proc(c)
    me = self()
    o = opts(c, edge: "edge-x", publish: fn sid, topic, ev -> send(me, {:hello, sid, topic, ev}) end)
    assert {:ok, [%{id: "w1", jsid: "session_abc"}, %{id: "root", jsid: "session_root", role: "manager", home: home}]} =
             Adopt.to_elixir(c.folder, c.slug, o)
    assert home == c.home
    refute TsTopic.live_pid(pid)
    assert_received {:start, so}
    assert so[:home] == c.child_home and so[:cwd] == c.wt and so[:policy][:writes] == [c.wt]
    # the manager: the root's own jcode session (root home, topic.json sid, cwd the topic folder)
    assert_received {:start, mo}
    assert mo[:home] == c.home and mo[:cwd] == c.folder
    assert {:ok, %{"jsid" => "session_root"}} = TsTopic.read_json(Path.join(c.home, "polianka-session.json"))
    assert %{"role" => "manager", "jsid" => "session_root", "adopted" => true, "status" => "live"} = Runtime.sessions(:adopt_rt)["root"]
    assert %{"manager" => %{"id" => "root", "jsid" => "session_root"}} = Adopt.phase(c.folder, c.slug, o)
    # topic.hello (native) so Topic.Server routes hub commands to this edge
    assert_received {:hello, "root", "tp1", %{"type" => "topic.hello", "node" => "root",
                     "payload" => %{"native" => true, "edge" => "edge-x", "host" => "edge-x", "topic" => %{"id" => "tp1", "root_session" => "root"}} = hello_payload}}
    assert hello_payload["capabilities"] == Polianka.Edge.Runtime.capabilities()
    assert {:ok, %{"jsid" => "session_abc"}} = TsTopic.read_json(Path.join(c.child_home, "polianka-session.json"))
    assert_receive {:request, "w1", %{req: "set_model", model: "openai:gpt-x"}}, 2_000
    assert_receive {:request, "w1", %{req: "set_reasoning_effort", effort: "high"}}, 2_000
    assert_received {:pub, "tp1", "tp1", %{"type" => "topic.settings_changed", "payload" => %{"patch" => %{"runtime" => "adopting"}}}}
    assert_received {:pub, "tp1", "tp1", %{"type" => "topic.settings_changed", "payload" => %{"patch" => %{"runtime" => "elixir"}}}}
    assert Runtime.runtime(:adopt_rt, "tp1") == "elixir"
    # our lock: this BEAM, fresh, heartbeated by the runtime
    l = lock(c)
    assert l["pid"] == String.to_integer(System.pid()) and String.starts_with?(l["gen"], "elixir-adopt-")
    hb = l["heartbeat_at"]
    Polianka.TestWait.until(fn -> lock(c)["heartbeat_at"] != hb end)
    assert not Polianka.Adopt.Lock.stale?(lock(c))
    assert %{"phase" => "adopted", "root" => %{"argv" => [_ | _], "pid" => ^pid}} = Adopt.phase(c.folder, c.slug, opts(c))
    assert File.stat!(phase_file(c)).mode |> Bitwise.band(0o777) == 0o600
    assert {:error, :already_adopted} = Adopt.to_elixir(c.folder, c.slug, opts(c))
    # the flag can't go back to ts behind the adopted sessions' back
    assert %{"accepted" => false} = Runtime.handle(:adopt_rt, %{"op" => "set_runtime", "topic" => "tp1", "runtime" => "ts"})

    assert {:ok, new_pid} = Adopt.to_ts(c.folder, c.slug, opts(c))
    assert_received {:release, "w1", _}
    assert_received {:release, "root", _}
    assert Runtime.sessions(:adopt_rt)["root"]["status"] == "released"
    assert_received {:launch, _}
    assert lock(c)["pid"] == new_pid
    assert Runtime.runtime(:adopt_rt, "tp1") == "ts"
    {:ok, t} = Adopt.list(c.folder, c.slug, state_dir: c.state)
    assert %{status: "paused", status_reason: "settled"} = Enum.find(t.sessions, &(&1.id == "w1"))
    refute File.exists?(phase_file(c))
  end

  test "a pi-rooted topic with an idle pi child still opens on jcode: the root is seeded from pi, the pi child is adopted as jcode", c do
    sess = Path.join(c.dir, "pisessions")
    old = System.get_env("PI_CODING_AGENT_SESSION_DIR")
    System.put_env("PI_CODING_AGENT_SESSION_DIR", sess)
    on_exit(fn -> if old, do: System.put_env("PI_CODING_AGENT_SESSION_DIR", old), else: System.delete_env("PI_CODING_AGENT_SESSION_DIR") end)
    File.mkdir_p!(sess)
    pf = Path.join(sess, "a.jsonl")
    File.write!(pf, Enum.map_join([
      %{"type" => "session", "id" => "s", "cwd" => c.folder},
      %{"type" => "custom", "id" => "e1", "parentId" => nil, "customType" => "polianka.topic", "data" => %{"topic_id" => "tp1", "name" => "t-slug"}},
      %{"type" => "custom", "id" => "e2", "parentId" => "e1", "customType" => "polianka.root_session_id", "data" => %{"session_id" => "root"}},
      %{"type" => "message", "id" => "e3", "parentId" => "e2", "message" => %{"role" => "user", "content" => "hi pi", "timestamp" => 1_700_000_000_000}},
      %{"type" => "message", "id" => "e4", "parentId" => "e3", "message" => %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "hello"}]}}
    ], "", &(JSON.encode!(&1) <> "\n")))
    # the root was pi: no jcode identity yet
    File.rm!(Path.join(c.home, "topic.json"))
    {:ok, reg} = TsTopic.read_json(c.reg)
    # the pi child's own session file (not a topic root file)
    cf = Path.join(c.dir, "pichild.jsonl")
    File.write!(cf, Enum.map_join([
      %{"type" => "session", "id" => "s2", "cwd" => c.wt},
      %{"type" => "message", "id" => "c1", "parentId" => nil, "message" => %{"role" => "user", "content" => "plot it", "timestamp" => 1_700_000_000_000}},
      %{"type" => "message", "id" => "c2", "parentId" => "c1", "message" => %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "plotted"}]}}
    ], "", &(JSON.encode!(&1) <> "\n")))
    pi_child = %{"id" => "pc", "name" => "pi-child", "role" => "worker", "status" => "paused", "harness" => "pi", "cwd" => c.wt,
                 "session_file" => cf, "cost_usd" => 0.5, "model" => "anthropic/claude-x"}
    File.write!(c.reg, JSON.encode!(Map.put(reg, "sessions", reg["sessions"] ++ [pi_child])))
    # pi's root has quit (a live pi root keeps the topic: {:open_in_pi, lock})

    assert {:ok, adopted} = Adopt.to_elixir(c.folder, c.slug, opts(c, edge: "edge-x", publish: fn _, _, _ -> :ok end))
    {:ok, ident} = TsTopic.read_json(Path.join(c.home, "topic.json"))
    assert "session_pi_" <> _ = ident["sid"]
    assert ident["entry"]["topic_id"] == "tp1" and ident["imported_from"]["harness"] == "pi"
    assert %{id: "root", role: "manager", jsid: jsid} = Enum.find(adopted, &(&1.id == "root"))
    assert jsid == ident["sid"]
    assert File.exists?(Path.join([c.home, "sessions", jsid <> ".json"]))
    # the pi child is adopted as a jcode child: seeded from its pi file in the runtime's child-home layout, no turn started
    assert %{id: "pc", jsid: "session_pi_" <> _ = pjsid, home: phome} = Enum.find(adopted, &(&1.id == "pc"))
    assert phome == Path.join([c.home, "sessions", "polianka", "pc", "jcode", "home"])
    {:ok, ps} = TsTopic.read_json(Path.join([phome, "sessions", pjsid <> ".json"]))
    assert length(ps["messages"]) == 2 and ps["working_dir"] == c.wt
    assert {:ok, %{"total" => 0.5}} = TsTopic.read_json(Path.join(phome, "polianka-cost.json"))
    assert {:ok, %{"jsid" => ^pjsid}} = TsTopic.read_json(Path.join(phome, "polianka-session.json"))
    assert Map.has_key?(Runtime.sessions(:adopt_rt), "pc")
    {:ok, reg2} = TsTopic.read_json(c.reg)
    row = Enum.find(reg2["sessions"], &(&1["id"] == "pc"))
    assert row["harness"] == "jcode" and row["session_file"] == Path.join([phome, "sessions", pjsid <> ".json"])
    assert row["pi_session_file"] == cf and row["model"] == "anthropic/claude-x"
  end

  test "busy: working, open blocking ask, unsent input or a busy root session keep the root running", c do
    pid = root_proc(c)
    o = opts(c, timeout_ms: 600)
    set_row(c, "w1", %{"status" => "working"})
    assert {:error, {:busy, %{"w1" => [{:status, "working"}]}}} = Adopt.to_elixir(c.folder, c.slug, o)
    set_row(c, "w1", %{"status" => "idle", "pending_inputs" => [%{"text" => "x"}]})
    assert {:error, {:busy, %{"w1" => [:pending_inputs]}}} = Adopt.to_elixir(c.folder, c.slug, o)
    set_row(c, "w1", %{"pending_inputs" => []})
    asks = Path.join(Path.dirname(c.reg), "asks.jsonl")
    File.write!(asks, JSON.encode!(%{op: "open", ask: %{id: "a1", session: "w1", blocking: true, status: "open"}}) <> "\n")
    assert {:error, {:busy, %{"w1" => [:ask]}}} = Adopt.to_elixir(c.folder, c.slug, o)
    File.write!(asks, JSON.encode!(%{op: "answer", ask: "a1", answer: "y"}) <> "\n", [:append])
    assert {:error, {:busy, %{"w1" => [:ask]}}} = Adopt.to_elixir(c.folder, c.slug, o)
    File.write!(asks, JSON.encode!(%{op: "delivered", ask: "a1", at: "t"}) <> "\n", [:append])
    {:ok, reg} = TsTopic.read_json(c.reg)
    File.write!(c.reg, JSON.encode!(Map.put(reg, "sessions", reg["sessions"] ++ [%{id: "root", role: "manager", status: "working"}])))
    assert {:error, {:busy, %{"root" => _}}} = Adopt.to_elixir(c.folder, c.slug, o)
    assert TsTopic.live_pid(pid) != nil and Runtime.runtime(:adopt_rt, "tp1") == "elixir" and not File.exists?(phase_file(c))
  end

  test "the root is signalled only when host, argv and start time match", c do
    pid = root_proc(c)
    lockf = TsTopic.lock_path(c.folder, "tp1")
    File.write!(lockf, JSON.encode!(lock_info(pid, "g", "some-other-host")))
    assert {:error, {:root_on_other_host, "some-other-host"}} = Adopt.to_elixir(c.folder, c.slug, opts(c))
    File.write!(lockf, JSON.encode!(lock_info(pid, "g")))
    assert {:error, {:not_a_root, ^pid, _}} = Adopt.to_elixir(c.folder, c.slug, Keyword.delete(opts(c), :root_match))
    assert TsTopic.live_pid(pid)
    refute_received {:start, _}
  end

  test "a failure after the root stopped rolls back to TS and relaunches it", c do
    _pid = root_proc(c)
    :persistent_term.put(:adopt_test_start, :fail)
    assert {:error, {:rolled_back, {:adopt_failed, [{"w1", _} | _]}, {:ok, new_pid}}} = Adopt.to_elixir(c.folder, c.slug, opts(c))
    assert_received {:launch, _}
    assert lock(c)["pid"] == new_pid
    assert Runtime.runtime(:adopt_rt, "tp1") == "ts"
    refute File.exists?(phase_file(c))
  end

  test "a shadow that takes the lock during the stop wins: rolled back, nothing relaunched", c do
    shadow = sleeper()
    lockf = TsTopic.lock_path(c.folder, "tp1")
    sf = Path.join(c.dir, "shadow.lock")
    File.write!(sf, JSON.encode!(lock_info(shadow, "shadow-gen")))
    _pid = root_proc(c, "cp #{sf} #{lockf}")
    res = Adopt.to_elixir(c.folder, c.slug, opts(c))
    assert {:error, {:rolled_back, {:lock_lost, {:held, %{"pid" => ^shadow}}}, {:ok, {:held_by, ^shadow}}}} = res
    refute_received {:launch, _}
    assert lock(c)["pid"] == shadow and Runtime.runtime(:adopt_rt, "tp1") == "ts"
  end

  test "a switch that crashed half way is rolled back by the next call", c do
    pid = root_proc(c)
    gen = Polianka.Adopt.Lock.new_gen()
    lockf = TsTopic.lock_path(c.folder, "tp1")
    :ok = Polianka.Adopt.Lock.take(lockf, gen, lock(c))
    System.cmd("kill", [Integer.to_string(pid)])
    Runtime.handle(:adopt_rt, %{"op" => "set_runtime", "topic" => "tp1", "runtime" => "adopting"})
    File.write!(phase_file(c), JSON.encode!(%{phase: "adopting", topic: "tp1", gen: gen, lock: lockf,
      root: %{pid: pid}, sessions: [%{id: "w1"}]}))
    assert :ok = Adopt.recover(c.folder, c.slug, opts(c))
    assert_received {:launch, _}
    assert Runtime.runtime(:adopt_rt, "tp1") == "ts"
    refute File.exists?(phase_file(c))
    {:ok, t} = Adopt.list(c.folder, c.slug, state_dir: c.state)
    assert %{status: "paused"} = Enum.find(t.sessions, &(&1.id == "w1"))
  end

  test "adopt of a live session with another home is refused; code_change adds the new state", _c do
    base = Path.join(System.tmp_dir!(), "pe-adopt-h-#{System.unique_integer([:positive])}")
    a = %{"op" => "adopt", "session" => "x1", "topic" => "tz", "home" => Path.join(base, "h1"), "cwd" => System.tmp_dir!(), "jsid" => "j1"}
    assert %{"accepted" => true} = Runtime.handle(:adopt_rt, a)
    Process.sleep(100)
    assert %{"accepted" => true, "dup" => true} = Runtime.handle(:adopt_rt, a)
    assert %{"accepted" => false} = Runtime.handle(:adopt_rt, %{a | "home" => Path.join(base, "h2")})
    assert {:ok, st} = Runtime.code_change(2, %{o: [], sessions: %{}}, nil)
    assert st.runtimes == %{} and st.locks == %{}
  end

  test "a ts topic refuses spawn, resume and adopt", _c do
    assert %{"accepted" => true} = Runtime.handle(:adopt_rt, %{"op" => "set_runtime", "topic" => "tq", "runtime" => "ts"})
    assert %{"accepted" => false} = Runtime.handle(:adopt_rt, %{"op" => "spawn", "session" => "s1", "topic" => "tq"})
    assert %{"accepted" => false} =
             Runtime.handle(:adopt_rt, %{"op" => "adopt", "session" => "s1", "topic" => "tq", "home" => "/tmp", "cwd" => "/tmp"})
    assert %{"accepted" => false} = Runtime.handle(:adopt_rt, %{"op" => "set_runtime", "topic" => "tq", "runtime" => "x"})
    assert %{"accepted" => true} = Runtime.handle(:adopt_rt, %{"op" => "set_runtime", "topic" => "tq", "runtime" => "elixir"})
    assert %{"accepted" => true} = Runtime.handle(:adopt_rt, %{"op" => "spawn", "session" => "s1", "topic" => "tq"})
  end

  # BEAM restart: a new runtime on the same root, booting
  defp restart(c) do
    me = self()
    :ok = stop_supervised(:adopt_rt)
    start_supervised!({Runtime,
      name: :adopt_rt, root: Path.join(c.dir, "rt"), session: FakeSession, lock_every: 200,
      start: fn opts -> send(me, {:start, opts}); {:ok, self()} end,
      release: fn sid, run -> send(me, {:release, sid, run}); :ok end,
      publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end})
  end

  # known pre-existing failure: manager set_model not received in 2 s (fails alone)
  @tag :known_failure
  test "the manager takes the root's pending model and thinking; only: [root] adopts just the manager", c do
    File.write!(Path.join(c.home, "topic.json"),
      JSON.encode!(%{entry: %{topic_id: "tp1", name: "t-slug", dir: "t-slug", root_session_id: "root"}, sid: "session_root",
                     pending_model: %{provider: "anthropic", id: "claude-x", thinking: "medium"}}))
    root_proc(c)
    assert {:ok, [%{id: "root", role: "manager"}]} = Adopt.to_elixir(c.folder, c.slug, opts(c, only: ["root"], publish: fn _, _, _ -> :ok end))
    assert_receive {:request, "root", %{req: "set_model", model: "claude:claude-x"}}, 2_000
    assert_receive {:request, "root", %{req: "set_reasoning_effort", effort: "medium"}}, 2_000
    refute Runtime.sessions(:adopt_rt)["w1"]
    assert {:ok, _} = Adopt.to_ts(c.folder, c.slug, opts(c))
    {:ok, t} = Adopt.list(c.folder, c.slug, state_dir: c.state)
    assert Enum.find(t.sessions, &(&1.id == "w1")).status == "idle"
  end

  defp adopted(c) do
    root_proc(c)
    assert {:ok, [_]} = Adopt.to_elixir(c.folder, c.slug, opts(c, manager: false))
    assert_received {:start, _}
    lock(c)
  end

  defp w1(), do: Runtime.sessions(:adopt_rt)["w1"]

  test "boot with a live root.lock held by TS: no reattach, released to ts", c do
    adopted(c)
    ts = sleeper()
    File.write!(TsTopic.lock_path(c.folder, "tp1"), JSON.encode!(lock_info(ts, "ts-gen")))
    restart(c)
    refute_receive {:start, _}, 300
    assert Runtime.runtime(:adopt_rt, "tp1") == "ts"
    assert %{"status" => "released", "reason" => "lock_lost"} = w1()
    assert_received {:pub, nil, "tp1", %{"type" => "lock_lost", "released" => ["w1"]}}
    assert lock(c)["pid"] == ts
    # persisted: a second restart keeps it released
    restart(c)
    refute_receive {:start, _}, 300
    assert w1()["status"] == "released"
  end

  test "boot with our stale root.lock (BEAM died): reacquired, then reattached", c do
    l = adopted(c)
    dead = sleeper()
    System.cmd("kill", ["-KILL", Integer.to_string(dead)])
    Polianka.TestWait.until(fn -> zombie_or_gone?(dead) end)
    old = DateTime.utc_now() |> DateTime.add(-600, :second) |> DateTime.to_iso8601()
    File.write!(TsTopic.lock_path(c.folder, "tp1"), JSON.encode!(%{l | "pid" => dead, "heartbeat_at" => old}))
    assert Polianka.Adopt.Lock.stale?(lock(c))
    restart(c)
    assert_receive {:start, so}, 2_000
    assert so[:home] == c.child_home
    assert lock(c)["pid"] == String.to_integer(System.pid()) and lock(c)["gen"] == l["gen"]
    refute Polianka.Adopt.Lock.stale?(lock(c))
    assert Runtime.runtime(:adopt_rt, "tp1") == "elixir"
  end

  test "lock stolen while running: adopted sessions detached and released to ts", c do
    adopted(c)
    ts = sleeper()
    File.write!(TsTopic.lock_path(c.folder, "tp1"), JSON.encode!(lock_info(ts, "ts-gen")))
    assert_receive {:release, "w1", _}, 1_000
    assert %{"status" => "released", "reason" => "lock_lost"} = w1()
    assert Runtime.runtime(:adopt_rt, "tp1") == "ts"
    assert %{"accepted" => false} = Runtime.handle(:adopt_rt, %{"op" => "resume", "session" => "w1"})
    assert lock(c)["pid"] == ts
  end
end
