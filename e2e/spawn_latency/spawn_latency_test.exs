defmodule Polianka.E2E.SpawnLatencyTest do
  @moduledoc """
  §1/§7.1 spawn latency: spawn request -> first turn's first `text_delta`, with a
  ready spare worktree (Polianka.Worktrees) and a warm, reused jcode daemon (shared
  run dir). Target p50 < 1 s over 5 runs (one unmeasured warmup run first).

  Breakdown per run: worktree (spare take), session (daemon ensure + create_session +
  configure_tools, until :idle), first token (send -> first text_delta).

  Run: e2e/run_isolated.sh e2e/spawn_latency/spawn_latency_test.exs
  (PE_JCODE_BIN selects jcode; fake LLM test/support/fake_llm.py)
  """
  use ExUnit.Case, async: false

  alias Polianka.{Worktrees, Session.Server}

  @moduletag :e2e
  @moduletag timeout: 300_000
  @root Path.expand("../..", __DIR__)
  @runs 5

  setup do
    dir = Path.join("/tmp/pe-run", "spawnlat-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    for {name, spec} <- [
          {Polianka.Registry, {Registry, keys: :unique, name: Polianka.Registry}},
          {Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}},
          {Polianka.Sessions, {DynamicSupervisor, name: Polianka.Sessions, strategy: :one_for_one}},
          {Worktrees, Worktrees}
        ],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    repo = Path.join(dir, "repo")
    File.mkdir_p!(repo)
    sh!("cd #{repo} && git init -q -b master && for i in $(seq 1 200); do echo $i > f$i.txt; done && git add . && git -c user.name=t -c user.email=t@local commit -qm init")

    llm =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary, :exit_status, {:line, 4096},
        args: [Path.join(@root, "test/support/fake_llm.py"), "0"]
      ])

    port = receive do {^llm, {:data, {:eol, p}}} -> String.trim(p) after 10_000 -> flunk("fake llm") end
    {:os_pid, llm_pid} = Port.info(llm, :os_pid)
    run = Path.join(dir, "run")

    on_exit(fn ->
      System.cmd("kill", ["#{llm_pid}"])
      Polianka.Jcode.Daemon.reap(run)
      System.cmd("git", ["worktree", "prune"], cd: repo)
    end)

    {:ok, dir: dir, repo: repo, port: port, run: run}
  end

  test "spawn -> first text_delta p50 < 1 s (spare worktree, warm daemon)", c do
    {:ok, _} = Worktrees.ensure_repo(c.repo, spares: 2, cap: 3, poll_ms: 0, main: "master", pool_dir: Path.join(c.dir, "pool"))

    samples =
      for i <- 0..@runs do
        wait_ready(c.repo, 2, 600)
        Process.sleep(300)
        s = spawn_once(c, i)
        if i > 0, do: IO.puts("[spawn_latency] run #{i}: #{inspect(s)}")
        s
      end
      |> tl()

    tot = Enum.map(samples, & &1.total) |> Enum.sort()
    p50 = Enum.at(tot, div(length(tot), 2))
    avg = fn k -> div(Enum.sum(Enum.map(samples, & &1[k])), length(samples)) end

    IO.puts("""
    [spawn_latency] total ms #{inspect(Enum.map(samples, & &1.total))} p50 #{p50} max #{Enum.max(tot)}
    [spawn_latency] mean breakdown ms: worktree #{avg.(:worktree)}, session (daemon+create+configure) #{avg.(:session)}, first token #{avg.(:first_token)}
    """)

    assert p50 < 1000, "p50 #{p50} ms >= 1000 ms: #{inspect(samples)}"
  end

  defp spawn_once(c, i) do
    id = "sl#{i}"
    home = Path.join(c.dir, "#{id}/home")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "config.toml"), config(c.port))
    t0 = now()
    {:ok, %{path: wt, from_spare: true}} = Worktrees.spawn(c.repo, Path.join(c.dir, "wt#{i}"), "sl/#{i}")
    t1 = now()

    {:ok, _} =
      Polianka.Session.Supervisor.start(
        id: id, home: home, run: c.run, cwd: wt, connect_ms: 30_000,
        jcode_bin: System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/versions/657d20bdc/jcode"),
        policy: %{writes: [wt], enabled: ~w(bash write read edit)}
      )

    wait(fn -> match?(%{status: :idle}, safe_info(id)) end, 60_000)
    t2 = now()
    :ok = Server.subscribe(id)
    me = self()
    spawn(fn -> send(me, {:sent, Server.send_message(id, "text 3 5")}) end)
    first = first_delta(id)
    t3 = now()
    wait(fn -> match?(%{status: :idle, turns: n} when n >= 1, safe_info(id)) end, 30_000)
    %{total: t3 - t0, worktree: t1 - t0, session: t2 - t1, first_token: t3 - t2, text: first}
  end

  defp first_delta(id) do
    receive do
      {:session_event, ^id, %{"ev" => "text_delta"} = ev} -> ev["text"]
      {:session_event, ^id, %{"ev" => e} = ev} when e in ["turn_failed", "error", "session_errored"] -> flunk(inspect(ev))
      {:session_event, ^id, _} -> first_delta(id)
    after 30_000 -> flunk("no text_delta")
    end
  end

  defp config(port) do
    """
    [provider]
    default_provider = "fake"
    default_model = "fake"

    [providers.fake]
    type = "openai-compatible"
    base_url = "http://127.0.0.1:#{port}/v1"
    auth = "none"
    default_model = "fake"
    requires_api_key = false

    [[providers.fake.models]]
    id = "fake"
    """
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp safe_info(id), do: (try do Server.info(id) catch _, _ -> nil end)

  defp wait(f, ms) do
    dl = now() + ms
    Stream.repeatedly(fn -> f.() || (Process.sleep(10); false) end)
    |> Enum.find(fn ok -> ok || now() > dl end)
    f.() || flunk("timed out after #{ms} ms")
  end

  defp wait_ready(repo, n, tries) do
    if Enum.count(Worktrees.status(repo).spares, fn {_, sp} -> sp.state == :ready end) >= n or tries == 0,
      do: :ok,
      else: (Process.sleep(50); wait_ready(repo, n, tries - 1))
  end

  defp sh!(cmd) do
    {out, code} = System.cmd("sh", ["-c", cmd], stderr_to_stdout: true)
    if code != 0, do: raise("#{cmd}: #{out}")
    out
  end
end
