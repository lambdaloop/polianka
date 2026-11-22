defmodule Polianka.E2E.AdoptTest do
  @moduledoc """
  Adopting a TS-hosted session (docs/hosts-plan.md, lane hosts-B): a copy of the
  TS ext (var/ts-copy) runs the jcode root headless against this test's own core;
  the fake LLM (e2e/adopt/fake_llm_adopt.py) has the root spawn a jcode child whose
  first turn notes PINEAPPLE. Then `Polianka.Adopt.to_elixir/3` stops the root
  (no cancel) and a `Polianka.Edge.Runtime` adopts the child: same JCODE_HOME,
  same jcode session id; its next turn (E2E-SECOND) carries the earlier
  conversation. `Polianka.Adopt.to_ts/3` hands it back: the root is relaunched
  with its recorded command and the child's next TS turn (E2E-THIRD) carries the
  Elixir turn.

  Run: e2e/run_isolated.sh e2e/adopt/adopt_test.exs
  Needs node, python3, PE_JCODE_BIN (default ~/.jcode/builds/current/jcode), the jcode TS SDK.
  Never touches the live hub: own core, token, JCODE_HOME and state dirs under /tmp.
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 420_000

  alias Polianka.{Adopt, Topic}
  alias Polianka.Edge.Runtime

  @root Path.expand("../..", __DIR__)
  # the repo checkout (a snapshot build links var/ to it)
  @repo (case String.split(@root, "/var/wt/") do [main, _] -> main; _ -> @root end)
  @polianka Path.expand("../polianka", @repo)
  @jcode_bin System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/current/jcode")
  @jcode_sdk Path.expand("../jcode/sdk/typescript/dist/index.js", @repo)
  @slug "e2e-adopt"
  @token "tok-e2e-adopt"
  @host "e2e-adopt"

  setup_all do
    for {name, spec} <- [
          {Polianka.Registry, {Registry, keys: :unique, name: Polianka.Registry}},
          {Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}},
          {Polianka.Sessions, {DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one}},
          {Polianka.Topics, {DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one}},
          {Polianka.PubSub, {Phoenix.PubSub, name: Polianka.PubSub}}
        ],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    tmp = Path.join("/tmp", "pead#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    store = :e2e_adopt_store
    start_supervised!({Polianka.EventStore, path: Path.join(tmp, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off})
    Application.put_env(:polianka, Polianka.Topic, store: Polianka.EventStore, store_name: store, projection: Polianka.Projection, blobs: Polianka.Blobs)
    Application.put_env(:polianka, :ext_hosts, %{@token => @host})
    Polianka.Topic.HostAuth.reload()
    {:ok, bandit} = start_supervised({Bandit, plug: PoliankaWeb.ExtSocket, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    {:ok, tmp: tmp, port: port, store: store}
  end

  test "a TS-hosted child switches to Elixir with its conversation and jcode session id, then back", ctx do
    for {what, p} <- [jcode: @jcode_bin, sdk: @jcode_sdk, ext: Path.join(@polianka, "ext/bin/polianka-jcode.mjs")],
        do: assert(File.exists?(p), "missing #{what}: #{p}")

    node = System.find_executable("node") || flunk("node not on PATH")
    python = System.find_executable("python3") || flunk("python3 not on PATH")
    ext = copy_ts(Path.join(@repo, "var/ts-copy-adopt"))
    tmp = ctx.tmp
    llm_log = Path.join(tmp, "llm.jsonl")
    llm = start_llm(python, llm_log)
    {:os_pid, llm_pid} = Port.info(llm, :os_pid)
    on_exit(fn -> System.cmd("kill", ["#{llm_pid}"], stderr_to_stdout: true) end)
    llm_port = await_port(llm)
    IO.puts("e2e adopt: llm on #{llm_port}, tmp #{tmp}")

    project = Path.join(tmp, "p")
    home = Path.join(tmp, "home")
    state = Path.join(tmp, "s")
    for d <- [Path.join(project, ".pi"), Path.join(home, ".pi-agent"), Path.join(tmp, "c"), state], do: File.mkdir_p!(d)
    ws_base = "ws://127.0.0.1:#{ctx.port}"
    File.write!(Path.join(project, ".pi/hub.json"), JSON.encode!(%{"hub_url" => ws_base, "host_alias" => @host}))
    llm_env = [
      {"JCODE_OPENAI_COMPAT_API_BASE", "http://127.0.0.1:#{llm_port}/v1"},
      {"JCODE_OPENAI_COMPAT_DEFAULT_MODEL", "fake"},
      {"OPENAI_COMPAT_API_KEY", "loopback-test-only"},
      {"JCODE_NO_TELEMETRY", "1"},
      {"JCODE_DISABLE_TELEMETRY", "1"}
    ]
    env =
      [{"PATH", System.get_env("PATH")}, {"HOME", home}, {"JCODE_HOME", Path.join(home, ".jcode")}, {"JCODE_TEST_SESSION", "1"}] ++
        llm_env ++
        [{"PI_HUB_URL", ws_base}, {"POLIANKA_TOKEN", @token}, {"POLIANKA_CONFIG_DIR", Path.join(tmp, "c")},
         {"POLIANKA_STATE_DIR", state}, {"POLIANKA_JCODE_BIN", @jcode_bin}, {"POLIANKA_JCODE_SDK", @jcode_sdk},
         {"PI_CODING_AGENT_DIR", Path.join(home, ".pi-agent")}, {"POLIANKA_ACCESS_AUTOSTART", "1"},
         {"POLIANKA_SANDBOX_DISABLE", "1"}]

    log = Path.join(tmp, "launcher.log")
    launcher = Path.join(ext, "ext/bin/polianka-jcode.mjs")
    cmd = "exec setsid env -i #{Enum.map_join(env, " ", fn {k, v} -> "#{k}=#{sh_q(v)}" end)} " <>
            "#{sh_q(node)} #{sh_q(launcher)} #{@slug} --headless </dev/null >#{sh_q(log)} 2>&1"
    Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", "cd #{sh_q(project)} && #{cmd}"]])
    on_exit(fn -> reap_env(tmp) end)
    diag = fn -> diag(log, llm_log, project, tmp) end

    # 1. TS: root up, spawns a jcode child whose first turn notes PINEAPPLE
    wait(fn -> File.exists?(log) and File.read!(log) =~ "jcode manager ready:" end, 60_000, "jcode manager ready", diag)
    topic = wait(fn -> topic_ids() |> List.first() end, 20_000, "topic server", diag)
    root_id = wait(fn -> root_session(topic) end, 20_000, "root session", diag)
    {:ok, c1} = Topic.command(topic, %{"op" => "rpc", "node" => root_id, "actor" => "human", "via" => "e2e",
                                       "args" => %{"rpc" => %{"type" => "prompt", "message" => "E2E-SPAWN start the worker"}}})
    assert wait(fn -> cmd_done(topic, c1["id"]) end, 30_000, "spawn rpc", diag)["status"] == "ok"
    wait(fn -> llm_saw?(llm_log, ~s("noted", "PINEAPPLE")) end, 90_000, "child's first turn", diag)

    # the topic.hello (native) Adopt emits goes straight onto the core topic; native hub commands go to the runtime
    opts = [state_dir: state, runtime: :e2e_adopt_rt, run_root: Path.join(tmp, "r"), timeout_ms: 60_000, edge: "e2e-edge",
            publish: fn _sid, t, ev -> {:ok, _} = Topic.append(t, [ev]) end]
    Application.put_env(:polianka, :native_command_sender, fn _edge, _id, frame ->
      {:ok, Runtime.handle(:e2e_adopt_rt, Map.put(frame, "session", frame["node"]))}
    end)
    on_exit(fn -> Application.delete_env(:polianka, :native_command_sender) end)
    rpc = fn node, msg ->
      {:ok, c} = Topic.command(topic, %{"op" => "rpc", "node" => node, "actor" => "human", "via" => "e2e",
                                        "args" => %{"rpc" => %{"type" => "prompt", "message" => msg}}})
      wait(fn -> cmd_done(topic, c["id"]) end, 30_000, "rpc #{msg} done", diag)
      |> then(&if(&1["status"] == "ok", do: &1, else: (Process.sleep(2_000); nil)))
    end
    child = wait(fn ->
      with {:ok, t} <- Adopt.list(project, @slug, opts),
           %{status: s} = c when s != "working" <- Enum.find(t.sessions, &(&1.harness == "jcode" and is_binary(&1.jsid) and &1.parent not in [nil, ""])),
           do: c, else: (_ -> nil)
    end, 60_000, "child idle in the TS registry", diag)
    IO.puts("e2e adopt: child #{child.id} jsid #{child.jsid} home #{child.home}")
    assert child.cwd && child.home && child.jsid

    # 2. switch to Elixir: the root stops, the edge runtime attaches the same jcode session
    for {k, v} <- llm_env, do: System.put_env(k, v)
    start_supervised!({Runtime, name: :e2e_adopt_rt, root: Path.join(tmp, "rt"), boot: false, jcode_bin: @jcode_bin,
                       publish: fn _sid, _topic, _ev -> :ok end})
    {:ok, t0} = Adopt.list(project, @slug, opts)
    root_jsid = t0.root_jsid
    assert is_binary(root_jsid)
    assert {:ok, res} = Adopt.to_elixir(project, @slug, opts)
    assert [%{id: id, jsid: jsid}] = Enum.reject(res, &(&1.role == "manager"))
    assert id == child.id and jsid == child.jsid
    # the manager moved too: the root's own jcode session, same id
    assert [%{id: ^root_id, jsid: ^root_jsid}] = Enum.filter(res, &(&1.role == "manager"))
    wait(fn -> match?(%{jsid: ^root_jsid}, safe_info(root_id)) end, 30_000, "manager attached the root's jcode session", diag)
    wait(fn -> topic_native(topic) == "e2e-edge" end, 10_000, "topic routed natively", diag)
    assert Runtime.runtime(:e2e_adopt_rt, topic_id(project, opts)) == "elixir"
    wait(fn -> match?(%{jsid: ^jsid}, safe_info(id)) end, 30_000, "Session.Server attached the saved jcode session", diag)
    assert safe_info(id).adopted
    {:ok, ta} = Adopt.list(project, @slug, opts)
    assert ta.lock["pid"] == String.to_integer(System.pid()), "root.lock not held by this BEAM: #{inspect(ta.lock)}"
    assert Adopt.phase(project, @slug, opts)["phase"] == "adopted"

    # 3. a turn under Elixir sees the TS-hosted conversation
    assert %{"accepted" => true} =
             Runtime.handle(:e2e_adopt_rt, %{"op" => "rpc", "session" => id, "rpc" => %{"type" => "prompt", "message" => "E2E-SECOND which word?"}})
    req = wait(fn -> llm_request(llm_log, "E2E-SECOND") end, 60_000, "Elixir turn reached the LLM", diag)
    assert req =~ ~s("history", "PINEAPPLE"), "Elixir turn lacks the earlier conversation: #{String.slice(req, 0, 2000)}"
    wait(fn -> llm_saw?(llm_log, ~s("elixir", "turn", "done")) and idle?(id) end, 60_000, "Elixir turn done", diag)
    assert safe_info(id).jsid == child.jsid

    # 3b. a hub prompt reaches the adopted manager (Topic.Server -> edge runtime), with the root's transcript
    assert wait(fn -> rpc.(root_id, "E2E-BOSS who runs the topic?") end, 60_000, "manager rpc", diag)["status"] == "ok"
    reqm = wait(fn -> llm_request(llm_log, "E2E-BOSS") end, 60_000, "manager turn reached the LLM", diag)
    assert reqm =~ ~s("manager", "answers", "ROOTHIST"), "manager turn lacks the root's conversation: #{String.slice(reqm, 0, 2000)}"
    wait(fn -> llm_saw?(llm_log, ~s("manager", "answers", "ROOTHIST")) and idle?(root_id) end, 60_000, "manager answered", diag)
    assert safe_info(root_id).jsid == root_jsid

    # 4. hand back to TS: the root is relaunched with its recorded command; the child's next TS turn sees the Elixir turn
    assert {:ok, new_root} = Adopt.to_ts(project, @slug, opts)
    IO.puts("e2e adopt: root relaunched pid #{new_root}")
    assert Runtime.runtime(:e2e_adopt_rt, topic_id(project, opts)) == "ts"
    wait(fn -> topic_ids() != [] and root_session(topic) end, 60_000, "root back on the core", diag)
    wait(fn -> topic_native(topic) == nil end, 60_000, "TS root's hello cleared native", diag)
    send_child = fn ->
      {:ok, c} = Topic.command(topic, %{"op" => "rpc", "node" => id, "actor" => "human", "via" => "e2e",
                                        "args" => %{"rpc" => %{"type" => "prompt", "message" => "E2E-THIRD back on ts"}}})
      wait(fn -> cmd_done(topic, c["id"]) end, 30_000, "child rpc done", diag)
      |> then(&if(&1["status"] == "ok", do: &1, else: (Process.sleep(2_000); nil)))
    end
    wait(fn -> File.read!(log) =~ "jcode manager ready:" end, 60_000, "relaunched root ready", diag)
    c3 = wait(send_child, 60_000, "child rpc after hand-back", diag)
    assert c3["status"] == "ok", "child rpc: #{inspect(c3)}"
    req3 = wait(fn -> llm_request(llm_log, "E2E-THIRD") end, 90_000, "TS turn after hand-back", diag)
    assert req3 =~ ~s("history", "PINEAPPLE", "SECOND"), "TS turn lacks history: #{req3}"
    {:ok, t} = Adopt.list(project, @slug, opts)
    assert Enum.find(t.sessions, &(&1.id == id)).jsid == child.jsid

    # 5. the relaunched TS root resumes the same jcode session: a hub prompt reaches it with the Elixir turn in history
    assert t.root_jsid == root_jsid
    assert wait(fn -> rpc.(root_id, "E2E-BACK still there?") end, 60_000, "root rpc after hand-back", diag)["status"] == "ok"
    reqb = wait(fn -> llm_request(llm_log, "E2E-BACK") end, 90_000, "TS root turn after hand-back", diag)
    assert reqb =~ ~s("root", "back", "BOSSHIST"), "TS root lacks the manager's Elixir turn: #{String.slice(reqb, 0, 2000)}"
    wait(fn -> llm_saw?(llm_log, ~s("root", "back", "BOSSHIST")) end, 60_000, "TS root answered", diag)
  end

  defp topic_native(topic) do
    case Registry.lookup(Polianka.Registry, {:topic, topic}) do
      [{pid, _} | _] -> :sys.get_state(pid).native
      _ -> :none
    end
  end

  # ---------------------------------------------------------------- helpers

  defp topic_id(project, opts), do: (with {:ok, t} <- Adopt.list(project, @slug, opts), do: t.entry["topic_id"])
  defp safe_info(id), do: (try do Polianka.Session.Server.info(id) catch _, _ -> nil end)
  defp idle?(id), do: match?(%{status: :idle}, safe_info(id))

  defp llm_request(log, marker) do
    File.exists?(log) && log |> File.read!() |> String.split("\n") |> Enum.find(&(&1 =~ marker))
  end

  defp copy_ts(dest) do
    File.rm_rf!(dest)
    File.mkdir_p!(dest)
    {_, 0} = System.cmd("cp", ["-rL", Path.join(@polianka, "ext"), Path.join(@polianka, "package.json"), dest])
    File.ln_s!(Path.join(@polianka, "node_modules"), Path.join(dest, "node_modules"))
    dest
  end

  defp start_llm(python, log) do
    script = Path.join(__DIR__, "fake_llm_adopt.py")
    Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, {:line, 1024},
      args: ["-c", "FAKE_LLM_LOG=#{sh_q(log)} exec #{sh_q(python)} -u #{sh_q(script)} 0"]])
  end

  defp await_port(p) do
    receive do
      {^p, {:data, {:eol, line}}} -> String.to_integer(String.trim(line))
      {^p, {:exit_status, s}} -> flunk("fake llm exited #{s}")
    after
      10_000 -> flunk("fake llm did not start")
    end
  end

  defp sh_q(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"
  defp topic_ids, do: Registry.select(Polianka.Registry, [{{{:topic, :"$1"}, :_, :_}, [], [:"$1"]}])

  defp rows(topic, table) do
    case (try do Topic.rows(topic, table) catch _, _ -> [] end) do
      {:ok, rows} -> rows
      rows when is_list(rows) -> rows
      _ -> []
    end
  end

  defp root_session(topic), do: Enum.find_value(rows(topic, "sessions"), fn s -> if s["parent"] in [nil, ""], do: s["id"] end)

  defp cmd_done(topic, id) do
    case Topic.get_command(topic, id) do
      {:ok, %{"status" => s} = c} when s in ["ok", "failed", "expired"] -> c
      {:ok, %{state: s} = c} when s in [:ok, :failed, :expired, "ok", "failed", "expired"] ->
        Map.new(c, fn {k, v} -> {to_string(k), if(is_atom(v) and v not in [nil, true, false], do: to_string(v), else: v)} end)
      _ -> nil
    end
  end

  defp llm_saw?(log, text), do: File.exists?(log) and File.read!(log) =~ text

  defp wait(f, ms, what, diag), do: do_wait(f, System.monotonic_time(:millisecond) + ms, what, diag)

  defp do_wait(f, deadline, what, diag) do
    case f.() do
      v when v not in [nil, false] -> v
      _ ->
        if System.monotonic_time(:millisecond) > deadline,
          do: flunk("timed out waiting for #{what}\n#{diag.()}"),
          else: (Process.sleep(250); do_wait(f, deadline, what, diag))
    end
  end

  defp diag(log, llm_log, project, tmp) do
    tail = fn p, n -> if File.exists?(p), do: p |> File.read!() |> String.slice(-n, n), else: "(none)" end
    children = Path.wildcard(Path.join(project, "**/*.stderr.log")) |> Enum.map_join("\n", &tail.(&1, 2000))
    daemons = Path.wildcard(Path.join(tmp, "r/*/*.log")) |> Enum.map_join("\n", &tail.(&1, 2000))
    jlogs = Path.wildcard(Path.join(tmp, "**/logs/*.log")) |> Enum.map_join("\n", &("== #{&1}\n" <> tail.(&1, 3000)))
    infos = topic_ids() |> Enum.flat_map(&rows(&1, "sessions")) |> Enum.map_join("\n", &inspect(safe_info(&1["id"]), limit: 30))
    "--- launcher ---\n#{tail.(log, 5000)}\n--- children ---\n#{children}\n--- elixir daemons ---\n#{daemons}\n--- llm ---\n#{tail.(llm_log, 2000)}\n--- sessions ---\n#{infos}\n--- jcode logs ---\n#{jlogs}"
  end

  # kill exactly the processes carrying this test's private dirs
  defp reap_env(tmp) do
    pids =
      for p <- File.ls!("/proc"), String.match?(p, ~r/^\d+$/),
          env = (case File.read("/proc/#{p}/environ") do {:ok, e} -> e; _ -> "" end),
          String.contains?(env, "POLIANKA_STATE_DIR=#{tmp}/") or String.contains?(env, "JCODE_HOME=#{tmp}/") or
            String.contains?(env, "JCODE_RUNTIME_DIR=#{tmp}/"),
          do: p
    if pids != [], do: System.cmd("kill", ["-TERM" | pids], stderr_to_stdout: true)
    :ok
  end
end
