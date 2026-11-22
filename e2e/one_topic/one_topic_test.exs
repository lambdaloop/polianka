defmodule Polianka.E2E.OneTopicTest do
  @moduledoc """
  One topic end to end against the Elixir core (docs/phase1.md L1c):
  a copy of the TS ext (var/ts-copy) runs the jcode root headless, pointed at this core's
  /ws/ext on a spare port; the fake LLM (e2e/one_topic/fake_llm_one_topic.py) scripts
  root `hub_spawn` -> jcode child `hub_ask`; the ask is answered from the Elixir side
  (`Topic.command` op `answer_ask`) and the child's next LLM turn sees the answer.

  Run: mix test --include e2e e2e/one_topic/one_topic_test.exs
  Needs node, python3, ~/.jcode/builds/versions/3780cbe6c/jcode and the jcode TS SDK.
  Never touches the live hub: own core, own token, own JCODE_HOME / state dirs under /tmp.
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 300_000

  alias Polianka.Topic

  @root Path.expand("../..", __DIR__)
  @polianka Path.expand("../polianka", @root)
  @jcode_bin System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/versions/3780cbe6c/jcode")
  @jcode_sdk Path.expand("../jcode/sdk/typescript/dist/index.js", @root)
  @slug "e2e-one-topic"
  @token "tok-e2e-one-topic"
  @host "e2e-one"

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    tmp = Path.join("/tmp", "pe1t#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    store = :e2e_one_topic_store

    start_supervised!(
      {Polianka.EventStore, path: Path.join(tmp, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    Application.put_env(:polianka, :ext_hosts, %{@token => @host})
    Polianka.Topic.HostAuth.reload()

    {:ok, bandit} = start_supervised({Bandit, plug: PoliankaWeb.ExtSocket, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    {:ok, tmp: tmp, port: port, store: store}
  end

  test "handshake -> topic -> child -> ask answered from the Elixir side", ctx do
    for {what, p} <- [jcode: @jcode_bin, sdk: @jcode_sdk, ext: Path.join(@polianka, "ext/bin/polianka-jcode.mjs")],
        do: assert(File.exists?(p), "missing #{what}: #{p}")

    node = System.find_executable("node") || flunk("node not on PATH")
    python = System.find_executable("python3") || flunk("python3 not on PATH")
    IO.puts("e2e: copying ts")
    ext = copy_ts(Path.join(@root, "var/ts-copy"))

    tmp = ctx.tmp
    llm_log = Path.join(tmp, "llm.jsonl")
    llm = start_llm(python, llm_log)
    {:os_pid, llm_pid} = Port.info(llm, :os_pid)
    on_exit(fn -> System.cmd("kill", ["#{llm_pid}"], stderr_to_stdout: true) end)
    llm_port = await_port(llm)
    IO.puts("e2e: llm on #{llm_port}, tmp #{ctx.tmp}")

    project = Path.join(tmp, "p")
    home = Path.join(tmp, "home")
    for d <- [Path.join(project, ".pi"), Path.join(home, ".pi-agent"), Path.join(tmp, "c"), Path.join(tmp, "s")],
        do: File.mkdir_p!(d)

    ws_base = "ws://127.0.0.1:#{ctx.port}"
    File.write!(Path.join(project, ".pi/hub.json"), JSON.encode!(%{"hub_url" => ws_base, "host_alias" => @host}))

    env = [
      {"PATH", System.get_env("PATH")},
      {"HOME", home},
      {"JCODE_HOME", Path.join(home, ".jcode")},
      {"JCODE_TEST_SESSION", "1"},
      {"JCODE_NO_TELEMETRY", "1"},
      {"JCODE_DISABLE_TELEMETRY", "1"},
      {"JCODE_OPENAI_COMPAT_API_BASE", "http://127.0.0.1:#{llm_port}/v1"},
      {"JCODE_OPENAI_COMPAT_DEFAULT_MODEL", "fake"},
      {"OPENAI_COMPAT_API_KEY", "loopback-test-only"},
      {"PI_HUB_URL", ws_base},
      {"POLIANKA_TOKEN", @token},
      {"POLIANKA_CONFIG_DIR", Path.join(tmp, "c")},
      {"POLIANKA_STATE_DIR", Path.join(tmp, "s")},
      {"POLIANKA_JCODE_BIN", @jcode_bin},
      {"POLIANKA_JCODE_SDK", @jcode_sdk},
      {"PI_CODING_AGENT_DIR", Path.join(home, ".pi-agent")},
      {"POLIANKA_ACCESS_AUTOSTART", "1"},
      {"POLIANKA_SANDBOX_DISABLE", "1"}
    ]

    log = Path.join(tmp, "launcher.log")
    launcher = Path.join(ext, "ext/bin/polianka-jcode.mjs")
    # no parent environment: `env -i` + the explicit list (no real auth, proxies or jcode config)
    cmd = "exec setsid env -i #{Enum.map_join(env, " ", fn {k, v} -> "#{k}=#{sh_q(v)}" end)} " <>
            "#{sh_q(node)} #{sh_q(launcher)} #{@slug} --headless </dev/null >#{sh_q(log)} 2>&1"
    root = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", "cd #{sh_q(project)} && #{cmd}"]])
    {:os_pid, os_pid} = Port.info(root, :os_pid)
    on_exit(fn ->
      System.cmd("kill", ["-TERM", "-#{os_pid}"], stderr_to_stdout: true)
      reap_env(tmp)
    end)

    diag = fn -> diag(log, llm_log, project) end

    # 1. handshake: the root says hello to this core and the topic server starts
    wait(fn -> File.exists?(log) and File.read!(log) =~ "jcode manager ready:" end, 60_000, "jcode manager ready", diag)
    topic = wait(fn -> topic_ids() |> List.first() end, 20_000, "topic server started by the ext hello", diag)
    root_id = wait(fn -> root_session(topic) end, 20_000, "root session in the projection", diag)

    # 2. topic: the root takes a prompt (command op rpc, like POST /api/nodes/:id/send)
    {:ok, cmd} =
      Topic.command(topic, %{"op" => "rpc", "node" => root_id, "actor" => "human", "via" => "e2e",
        "args" => %{"rpc" => %{"type" => "prompt", "message" => "E2E-SPAWN start the worker", "streamingBehavior" => "steer"}}})

    done = wait(fn -> cmd_done(topic, cmd["id"]) end, 30_000, "rpc command result", diag)
    assert done["status"] == "ok", inspect(done)

    # 3. child: the root's hub_spawn creates a jcode child, ingested under the root
    child = wait(fn -> child_session(topic, root_id) end, 60_000, "spawned child session", diag)
    wait(fn -> llm_saw?(llm_log, ~s("root", "saw", "spawn")) end, 30_000, "root's post-spawn turn", diag)

    # 4. ask: the child's hub_ask reaches the core; answer it from here
    ask = wait(fn -> open_ask(topic) end, 60_000, "child's ask in the projection", diag)

    {:ok, acmd} =
      Topic.command(topic, %{"op" => "answer_ask", "node" => ask["node"] || child["id"], "actor" => "human", "via" => "e2e",
        "args" => %{"ask" => ask["id"], "text" => "E2E-ANSWER yes, go"}})

    adone = wait(fn -> cmd_done(topic, acmd["id"]) end, 30_000, "answer_ask command result", diag)
    assert adone["status"] == "ok", inspect(adone)

    # the child's next LLM turn carries the answer
    wait(fn -> llm_saw?(llm_log, "E2E-ANSWER") end, 60_000, "answer delivered to the child's LLM", diag)

    {:ok, pull} = Topic.command(topic, %{"op" => "transcript_pull", "node" => child["id"],
      "actor" => "human", "via" => "e2e", "args" => %{"node" => child["id"], "full" => true}})

    pulled = wait(fn -> cmd_done(topic, pull["id"]) end, 30_000, "transcript pull result", diag)
    assert pulled["status"] == "ok", inspect(pulled)
    entries = Polianka.EventStore.Reader.entities(ctx.store, "transcript_entry", child["id"])
    assert is_list(entries) and entries != []
    assert Enum.any?(entries, fn {_id, entry} -> JSON.encode!(entry) =~ "E2E-ANSWER" end)
  end

  # ---------------------------------------------------------------- helpers

  defp copy_ts(dest) do
    File.rm_rf!(dest)
    File.mkdir_p!(dest)
    {_, 0} = System.cmd("cp", ["-rL", Path.join(@polianka, "ext"), Path.join(@polianka, "package.json"), dest])
    File.ln_s!(Path.join(@polianka, "node_modules"), Path.join(dest, "node_modules"))
    dest
  end

  defp start_llm(python, log) do
    script = Path.join(__DIR__, "fake_llm_one_topic.py")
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
    case Topic.rows(topic, table) do
      {:ok, rows} -> rows
      rows when is_list(rows) -> rows
      _ -> []
    end
  end

  defp root_session(topic) do
    Enum.find_value(rows(topic, "sessions"), fn s -> if s["parent"] in [nil, ""], do: s["id"] end)
  end

  defp child_session(topic, root_id), do: Enum.find(rows(topic, "sessions"), &(&1["parent"] == root_id))

  defp open_ask(topic) do
    Enum.find(rows(topic, "asks"), fn a -> (a["status"] || "open") == "open" and a["takeaway"] == "E2E pick one" end)
  end

  defp cmd_done(topic, id) do
    case Topic.get_command(topic, id) do
      {:ok, %{"status" => s} = c} when s in ["ok", "failed", "expired"] -> c
      {:ok, %{state: s} = c} when s in [:ok, :failed, :expired, "ok", "failed", "expired"] -> stringify(c)
      _ -> nil
    end
  end

  defp stringify(m), do: Map.new(m, fn {k, v} -> {to_string(k), if(is_atom(v) and v not in [nil, true, false], do: to_string(v), else: v)} end)

  defp llm_saw?(log, text), do: File.exists?(log) and File.read!(log) =~ text

  defp wait(f, ms, what, diag) do
    deadline = System.monotonic_time(:millisecond) + ms
    do_wait(f, deadline, what, diag)
  end

  defp do_wait(f, deadline, what, diag) do
    case f.() do
      v when v not in [nil, false] ->
        v

      _ ->
        if System.monotonic_time(:millisecond) > deadline do
          flunk("timed out waiting for #{what}\n#{diag.()}")
        else
          Process.sleep(200)
          do_wait(f, deadline, what, diag)
        end
    end
  end

  defp diag(log, llm_log, project) do
    tail = fn p, n -> if File.exists?(p), do: p |> File.read!() |> String.slice(-n, n), else: "(none)" end
    children = Path.wildcard(Path.join(project, "**/*.stderr.log")) |> Enum.map_join("\n", &tail.(&1, 3000))

    topics =
      for t <- topic_ids() do
        "#{t}: sessions=#{inspect(rows(t, "sessions") |> Enum.map(&Map.take(&1, ["id", "parent", "name", "status"])))} " <>
          "asks=#{inspect(rows(t, "asks") |> Enum.map(&Map.take(&1, ["id", "node", "status", "takeaway"])))}"
      end

    "--- launcher ---\n#{tail.(log, 6000)}\n--- children ---\n#{children}\n--- llm ---\n#{tail.(llm_log, 3000)}\n--- core ---\n#{Enum.join(topics, "\n")}"
  end

  # The TS root and its hosts and jcode daemons all carry the test's private
  # dirs in their env; kill exactly those (a group kill misses daemons that
  # setsid away), never anything else.
  defp reap_env(tmp) do
    pids =
      for p <- File.ls!("/proc"), String.match?(p, ~r/^\d+$/),
          env = (case File.read("/proc/#{p}/environ") do {:ok, e} -> e; _ -> "" end),
          String.contains?(env, "POLIANKA_STATE_DIR=#{tmp}/") or String.contains?(env, "JCODE_HOME=#{tmp}/"),
          do: p
    if pids != [], do: System.cmd("kill", ["-TERM" | pids], stderr_to_stdout: true)
    :ok
  end
end
