defmodule Polianka.E2E.TuiPromptTest do
  @moduledoc """
  A second jcode client on the session daemon's main socket (what the TUI does after
  /topic on an Elixir-hosted topic) sends a prompt; Session.Server must emit a durable
  "user" event with that text, once.

  Run: e2e/run_isolated.sh e2e/tui_prompt/tui_prompt_test.exs
  (PE_JCODE_BIN, default ~/.jcode/builds/current/jcode)
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 180_000

  @root Path.expand("../..", __DIR__)
  @bin System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/current/jcode")
  alias Polianka.Session.Server

  test "a prompt sent by another client on the daemon reaches the session events" do
    dir = Path.join("/tmp/pe-run", "tui-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    home = Path.join(dir, "home")
    run = Path.join(dir, "run")
    cwd = Path.join(dir, "cwd")
    for d <- [home, cwd], do: File.mkdir_p!(d)
    llm =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary, :exit_status, {:line, 4096},
        args: [Path.join(@root, "test/support/fake_llm.py"), "0"],
        env: [{~c"FAKE_LLM_LOG", String.to_charlist(Path.join(dir, "llm.jsonl"))}]
      ])
    port = receive do {^llm, {:data, {:eol, p}}} -> String.trim(p) after 10_000 -> flunk("fake llm") end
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
    id = "tui-#{System.unique_integer([:positive])}"
    opts = [id: id, home: home, run: run, cwd: cwd, jcode_bin: @bin, policy: %{writes: [cwd], enabled: ~w(bash)}, connect_ms: 30_000]
    try do
      {:ok, _} = Polianka.Session.Supervisor.start(opts)
      ok = Enum.find_value(1..600, fn _ -> (try do Server.info(id).status catch _, _ -> nil end) in [:idle, :working] || (Process.sleep(100); nil) end)
      assert ok
      :ok = Server.subscribe(id)
      spawn(fn -> Server.send_message(id, "text 2 0") end)
      first = collect([])
      assert List.last(Enum.map(first, & &1["ev"])) == "turn_done"
      jsid = Server.info(id).jsid
      Process.sleep(500)
      # a second harness client on the same daemon (the TUI attaches the same way: it is
      # not the client that owns the session's tools)
      {:ok, s} = :gen_tcp.connect({:local, Polianka.Jcode.Daemon.paths(run).api}, 0, [:binary, active: false])
      line = fn m -> :ok = :gen_tcp.send(s, [JSON.encode!(m), "\n"]) end
      line.(%{v: 1, id: 1, req: "hello", min_version: 1, max_version: 1, client: "jcode-tui-test", continue_on_disconnect: true})
      line.(%{v: 1, id: 2, req: "attach_session", session_id: jsid})
      Process.sleep(300)
      line.(%{v: 1, id: 3, req: "send_message", session_id: jsid, content: "text 2 0\nTUI-MARK-7 [context-ref: m00042 · 2.1K user]"})
      evs = collect([])
      Process.sleep(1500)
      evs = evs ++ drain([])
      names = Enum.map(evs, & &1["ev"])
      IO.puts("other-client turn events: #{inspect(names)}")
      :gen_tcp.close(s)
      users = Enum.filter(evs, &(&1["ev"] == "user"))
      assert [%{"text" => text}] = users, inspect(names)
      assert text =~ "TUI-MARK-7"
      refute text =~ "context-ref"
    after
      _ = DynamicSupervisor.terminate_child(Polianka.Sessions, GenServer.whereis(Polianka.Session.Supervisor.via(id)) || self())
      System.cmd("kill", ["#{llm_pid}"])
      Polianka.Jcode.Daemon.reap(run)
    end
  end

  defp collect(acc) do
    receive do
      {:session_event, _, %{"ev" => "turn_done"} = ev} -> Enum.reverse([ev | acc])
      {:session_event, _, ev} -> collect([ev | acc])
    after 60_000 -> Enum.reverse(acc)
    end
  end

  defp drain(acc) do
    receive do
      {:session_event, _, ev} -> drain([ev | acc])
    after 0 -> Enum.reverse(acc)
    end
  end
end
