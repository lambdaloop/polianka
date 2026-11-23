defmodule Polianka.E2E.TuiOrderTest do
  @moduledoc """
  Hub prompts (Server.send_message) and TUI prompts (a second harness client on the
  daemon's socket) interleaved: projected into the hub transcript (as the edge link does),
  every prompt and its reply stay in time order (fix 390e6e7: link_event ts + Transcript ts_ord).

  Run: e2e/run_isolated.sh e2e/tui_prompt/tui_order_test.exs
  (or without bwrap: mix test --include e2e e2e/tui_prompt/tui_order_test.exs)
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 300_000

  @root Path.expand("../..", __DIR__)
  @bin System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/current/jcode")
  alias Polianka.Session.Server
  alias Polianka.EventStore

  test "interleaved hub and TUI prompts and replies are in ts order in the transcript" do
    dir = Path.join(System.get_env("PE_RUN_DIR") || Path.join(System.tmp_dir!(), "pe-run"), "tuiord-#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    home = Path.join(dir, "home")
    run = Path.join(dir, "run")
    cwd = Path.join(dir, "cwd")
    for d <- [home, cwd], do: File.mkdir_p!(d)
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    {:ok, store} = EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: :off, disk_ms: :off, backup_hour: :off, lock_wait: 2_000)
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
    id = "tuiord-#{System.unique_integer([:positive])}"
    sid = "s_" <> id
    Process.put(:sid, sid)
    opts = [id: id, home: home, run: run, cwd: cwd, jcode_bin: @bin, policy: %{writes: [cwd], enabled: ~w(bash)}, connect_ms: 30_000]
    # as the edge link does: each event is stamped (link_event) and projected as it is emitted
    project = fn evs ->
      for ev <- evs, ev["type"] != "text_delta" do
        Polianka.EdgeLink.Native.project(EventStore, store, "t_ord", [ev])
      end
    end
    try do
      {:ok, _} = Polianka.Session.Supervisor.start(opts)
      ok = Enum.find_value(1..600, fn _ -> (try do Server.info(id).status catch _, _ -> nil end) in [:idle, :working] || (Process.sleep(100); nil) end)
      assert ok
      :ok = Server.subscribe(id)
      hub = fn n ->
        spawn(fn -> Server.send_message(id, "text 2 0\nHUB-#{n}") end)
        evs = collect([]); project.(evs); evs
      end
      hub.(1)
      jsid = Server.info(id).jsid
      Process.sleep(500)
      {:ok, s} = :gen_tcp.connect({:local, Polianka.Jcode.Daemon.paths(run).api}, 0, [:binary, active: false])
      line = fn m -> :ok = :gen_tcp.send(s, [JSON.encode!(m), "\n"]) end
      line.(%{v: 1, id: 1, req: "hello", min_version: 1, max_version: 1, client: "jcode-tui-test", continue_on_disconnect: true})
      line.(%{v: 1, id: 2, req: "attach_session", session_id: jsid})
      Process.sleep(300)
      tui = fn n ->
        line.(%{v: 1, id: 10 + n, req: "send_message", session_id: jsid, content: "text 2 0\nTUI-#{n}"})
        evs = collect([])
        Process.sleep(1200)
        evs = evs ++ drain([])
        IO.puts("TUI-#{n} events: #{inspect(Enum.map(evs, & &1["type"]))}")
        project.(evs); evs
      end
      tui.(1); hub.(2); tui.(2); hub.(3); tui.(3)
      :gen_tcp.close(s)

      rows = Polianka.EventStore.Reader.entities(store, "transcript_entry", sid) |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1["ord"])
      shape = Enum.map(rows, fn r -> {r["kind"], get_in(r, ["body", "text"]) |> to_string() |> String.slice(-6, 6), r["ts"]} end)
      IO.puts("transcript: #{inspect(shape, limit: :infinity)}")
      prompts = for {"user", t, _} <- shape, do: t |> String.split("\n") |> List.last()
      assert prompts == ~w(HUB-1 TUI-1 HUB-2 TUI-2 HUB-3 TUI-3), inspect(shape)
      # every prompt is followed by its reply before the next prompt
      kinds = Enum.map(rows, & &1["kind"]) |> Enum.chunk_by(&(&1 == "user"))
      assert length(Enum.filter(kinds, &(hd(&1) == "user"))) == 6
      assert Enum.all?(Enum.chunk_every(kinds, 2), fn
        [["user"], replies] -> "assistant_text" in replies
        _ -> false
      end), inspect(shape)
      # and by ts
      ts = for {_, _, t} <- shape, is_binary(t), do: t
      assert ts == Enum.sort(ts), inspect(shape)
    after
      _ = DynamicSupervisor.terminate_child(Polianka.Sessions, GenServer.whereis(Polianka.Session.Supervisor.via(id)) || self())
      System.cmd("kill", ["#{llm_pid}"])
      Polianka.Jcode.Daemon.reap(run)
    end
  end
  defp collect(acc) do
    receive do
      {:session_event, _, %{"ev" => "turn_done"} = ev} -> Enum.reverse([stamp(ev) | acc])
      {:session_event, _, ev} -> collect([stamp(ev) | acc])
    after 60_000 -> Enum.reverse(acc)
    end
  end

  defp stamp(ev), do: update_in(Server.link_event(ev), ["payload"], &Map.put(&1, "sid", Process.get(:sid)))

  defp drain(acc) do
    receive do
      {:session_event, _, ev} -> drain([stamp(ev) | acc])
    after 0 -> Enum.reverse(acc)
    end
  end
end
