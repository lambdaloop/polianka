defmodule Polianka.E2E.StopImmediateTest do
  @moduledoc """
  Click-to-idle for Stop, per session state, at the Session.Server boundary (the same
  `request(id, abort)` call the edge makes for a human abort). Each case starts its own
  session on a private daemon and fake LLM, triggers a state, waits, then sends the abort
  and measures:

    reply_ms      abort request answered by the session server
    turn_done_ms  first `turn_done` event after the click
    idle_ms       session status is :idle (click to idle)

  Prints one row per case. Run: e2e/run_isolated.sh e2e/stop_immediate/stop_immediate_test.exs
  (PE_JCODE_BIN, default ~/.jcode/builds/current/jcode; PE_STOP_OUT writes the rows as JSON)
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 600_000

  @root Path.expand("../..", __DIR__)
  @bin System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/current/jcode")
  alias Polianka.Session.Server

  # {case, prompt, extra fake LLM env, ms to wait after the turn starts before clicking, queued prompt}
  @cases [
    {"bash_tool_running", "cmds", [{"FAKE_LLM_CMDS", ~s(["sleep 60"])}], 2_000, nil},
    {"model_thinking", "sleep 60", [], 1_500, nil},
    {"streaming", "text 400 50", [], 2_000, nil},
    {"retry_backoff", "fail 503 99", [], 3_000, nil},
    {"queued_turn", "sleep 60", [], 1_500, "text 20 0"},
    {"ipython_cell", "ipy 60", [], 3_000, nil}
  ]

  test "stop reaches idle, per session state" do
    rows =
      for {name, prompt, env, wait, queued} <- @cases do
        IO.puts("case #{name}: starting")
        row = stop_case(name, prompt, env, wait, queued)
        IO.puts("case #{name}: #{inspect(Map.drop(row, [:events, :pre_events]))}")
        IO.puts("  before click: #{inspect(row.pre_events)}")
        IO.puts("  after click:  #{inspect(Enum.map(row.events, & &1["ev"]))}")
        row
      end

    table = Enum.map_join(rows, "\n", &format/1)
    IO.puts("\nname                reply_ms  turn_done_ms  idle_ms  outcome\n" <> table)

    case System.get_env("PE_STOP_OUT") do
      nil -> :ok
      path -> File.write!(path, JSON.encode!(Enum.map(rows, &Map.drop(&1, [:events, :pre_events]))))
    end

    for r <- rows, do: assert(r.idle_ms, "#{r.case} never went idle: #{inspect(r)}")
  end

  defp stop_case(name, prompt, env, wait, queued) do
    {id, llm_pid, run, dir} = start(env)

    try do
      spawn(fn -> Server.send_message(id, prompt) end)
      :ok = wait_status(id, :working, 15_000)
      Process.sleep(wait)

      if queued do
        spawn(fn -> Server.send_message(id, queued) end)
        Process.sleep(500)
      end

      pre = drain()
      t0 = now()
      reply = Server.request(id, Polianka.Harness.Jcode.Requests.abort(nil))
      reply_ms = ms(t0)
      {turn_done_ms, idle_ms, events} = wait_idle(id, t0, 30_000, nil, [])
      alive_idle = sleepers()
      Process.sleep(2_000)
      alive_2s = sleepers()
      procs_2s = procs_in(dir)
      post = drain()
      post_status = Server.info(id).status

      %{
        case: name,
        queued: queued,
        procs_2s_after_idle: procs_2s,
        post_status_2s_after_idle: post_status,
        post_events_2s_after_idle: post,
        reply: inspect(reply),
        reply_ms: reply_ms,
        turn_done_ms: turn_done_ms,
        idle_ms: idle_ms,
        events: events,
        pre_events: pre,
        dir: dir,
        sleep60_alive_at_idle: alive_idle,
        sleep60_alive_2s_after_idle: alive_2s
      }
    after
      _ =
        DynamicSupervisor.terminate_child(
          Polianka.Sessions,
          GenServer.whereis(Polianka.Session.Supervisor.via(id)) || self()
        )

      System.cmd("kill", ["#{llm_pid}"])
      Polianka.Jcode.Daemon.reap(run)
    end
  end

  defp start(env_extra) do
    dir = Path.join("/tmp/pe-run", "stop-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    home = Path.join(dir, "home")
    run = Path.join(dir, "run")
    cwd = Path.join(dir, "cwd")
    for d <- [home, cwd], do: File.mkdir_p!(d)

    llm =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        {:line, 4096},
        args: [Path.join(@root, "test/support/fake_llm.py"), "0"],
        env: [
          {~c"FAKE_LLM_LOG", String.to_charlist(Path.join(dir, "llm.jsonl"))}
          | Enum.map(env_extra, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
        ]
      ])

    port =
      receive do
        {^llm, {:data, {:eol, p}}} -> String.trim(p)
      after
        10_000 -> flunk("fake llm")
      end

    {:os_pid, llm_pid} = Port.info(llm, :os_pid)

    File.write!(Path.join(home, "config.toml"), """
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
    """)

    id = "stop-#{System.unique_integer([:positive])}"

    opts = [
      id: id,
      home: home,
      run: run,
      cwd: cwd,
      jcode_bin: @bin,
      policy: %{writes: [cwd], enabled: ~w(bash ipython)},
      connect_ms: 30_000
    ]

    {:ok, _} = Polianka.Session.Supervisor.start(opts)

    ok =
      Enum.find_value(1..600, fn _ ->
        try do
          Server.info(id).status
        catch
          _, _ -> nil
        end in [:idle, :working] ||
          (
            Process.sleep(100)
            nil
          )
      end)

    if !ok, do: flunk("session #{id} never came up")
    :ok = Server.subscribe(id)
    {id, llm_pid, run, dir}
  end

  defp wait_status(id, status, timeout), do: wait_status(id, status, timeout, now())

  defp wait_status(id, status, timeout, t) do
    cond do
      (try do
         Server.info(id).status
       catch
         _, _ -> nil
       end) == status ->
        :ok

      ms(t) > timeout ->
        :timeout

      true ->
        Process.sleep(20)
        wait_status(id, status, timeout, t)
    end
  end

  # records events after the click until the session reports idle
  defp wait_idle(id, t0, timeout, turn_done_ms, acc) do
    receive do
      {:session_event, _, ev} ->
        at = ms(t0)
        td = if ev["ev"] == "turn_done" and turn_done_ms == nil, do: at, else: turn_done_ms
        wait_idle(id, t0, timeout, td, [%{"ev" => ev["ev"], "at_ms" => at} | acc])
    after
      10 ->
        at = ms(t0)

        status =
          try do
            Server.info(id).status
          catch
            _, _ -> :unknown
          end

        cond do
          status == :idle -> {turn_done_ms, at, Enum.reverse(acc)}
          at > timeout -> {turn_done_ms, nil, Enum.reverse(acc)}
          true -> wait_idle(id, t0, timeout, turn_done_ms, acc)
        end
    end
  end

  defp drain(acc \\ []) do
    receive do
      {:session_event, _, ev} -> drain([ev["ev"] | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp sleepers do
    {out, _} = System.cmd("sh", ["-c", "ps -eo args | grep -x 'sleep 60' | grep -v grep | wc -l"])
    String.trim(out)
  end

  defp procs_in(dir) do
    cmd =
      "for p in /proc/[0-9]*; do if tr '\\0' '\\n' < $p/environ 2>/dev/null | grep -qx 'JCODE_HOME=#{dir}/home'; then echo \"$(basename $p) $(tr '\\0' ' ' < $p/cmdline | cut -c1-70)\"; fi; done 2>/dev/null"

    {out, _} = System.cmd("sh", ["-c", cmd])
    String.trim(out)
  end

  defp now, do: System.monotonic_time(:millisecond)
  defp ms(t0), do: now() - t0

  defp format(r) do
    String.pad_trailing(r.case, 19) <>
      String.pad_leading(to_string(r.reply_ms), 9) <>
      String.pad_leading(to_string(r.turn_done_ms || "-"), 14) <>
      String.pad_leading(to_string(r.idle_ms || "-"), 9) <>
      "  " <> if r.idle_ms, do: "idle", else: "NOT IDLE"
  end
end
