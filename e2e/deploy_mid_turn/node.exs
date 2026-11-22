# One "node" of the deploy_mid_turn e2e (run by deploy_mid_turn_test.exs):
#   mix run --no-start --no-compile e2e/deploy_mid_turn/node.exs PHASE DIR LLM_PORT
# PHASE "a": start the session, send "bg SECS", print MIDTURN once the
# background tool started (turn still open), then idle until SIGKILLed.
# PHASE "b": start the same session again (the restarted node) and wait for the
# background wake turn to finish. Events go to DIR/events-PHASE.jsonl.
# PHASE "swap": one node, no kill. Mid-turn ("sleep SECS") a new jcode binary path is
# configured (`:jcode_bin`, a copy of PE_JCODE_BIN = another file identity) and a
# check is forced; the swap must wait for turn_done, then a second turn runs on the
# new daemon. Prints SWAPPED_AT_IDLE and DONE.
[phase, dir, port] = System.argv()
{:ok, _} = Application.ensure_all_started(:logger)
for app <- [:crypto, :ssl], do: Application.ensure_all_started(app)
{:ok, _} = Registry.start_link(keys: :unique, name: Polianka.Registry)
{:ok, _} = Task.Supervisor.start_link(name: Polianka.Tasks)
{:ok, _} = DynamicSupervisor.start_link(name: Polianka.Sessions, strategy: :one_for_one)

id = "dmt"
home = Path.join(dir, "home")
File.mkdir_p!(home)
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
cwd = Path.join(dir, "repo")
File.mkdir_p!(cwd)
opts = [id: id, home: home, run: Path.join(dir, "run"), cwd: cwd,
        jcode_bin: System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/versions/3780cbe6c/jcode"),
        policy: %{writes: [cwd], enabled: ~w(bash write read edit)}, connect_ms: 30_000, bin_check_ms: 300]
{:ok, _} = Polianka.Session.Supervisor.start(opts)
alias Polianka.Session.Server
out = File.open!(Path.join(dir, "events-#{phase}.jsonl"), [:append])
wait = fn f, ms ->
  dl = System.monotonic_time(:millisecond) + ms
  Stream.repeatedly(fn -> Process.sleep(50); f.() end)
  |> Enum.find(fn ok -> ok || System.monotonic_time(:millisecond) > dl end)
end
status = fn -> try do Server.info(id).status catch _, _ -> nil end end
wait.(fn -> status.() in [:idle, :working] end, 60_000)
:ok = Server.subscribe(id)
IO.puts("CONNECTED #{inspect(Server.info(id))}")
log = fn ev -> IO.binwrite(out, JSON.encode!(Map.put(ev, "t_ms", System.os_time(:millisecond))) <> "\n") end

loop = fn loop, until ->
  receive do
    {:session_event, _, ev} ->
      log.(ev)
      if until.(ev), do: ev, else: loop.(loop, until)
  after 90_000 -> IO.puts("TIMEOUT"); System.halt(3)
  end
end

case phase do
  "a" ->
    secs = System.get_env("DMT_BG_SECS", "6")
    spawn(fn -> IO.puts("SEND #{inspect(Server.send_message(id, "bg #{secs}"))}") end)
    # the bg bash call is answered by jcode; the turn is still open until the LLM's final text
    kill_on = System.get_env("DMT_KILL_ON", "tool_done")
    loop.(loop, fn ev -> ev["ev"] == kill_on end)
    IO.puts("MIDTURN")
    # the "deploy": the node dies hard while the tool call is still open
    :os.cmd(~c"kill -9 #{System.pid()}")
    Process.sleep(:infinity)

  "swap" ->
    new_bin = Path.join(dir, "jcode-new")
    File.cp!(opts[:jcode_bin], new_bin)
    File.chmod!(new_bin, 0o755)
    spawn(fn -> IO.puts("SEND #{inspect(Server.send_message(id, "sleep 4"))}") end)
    loop.(loop, fn ev -> ev["ev"] == "message_accepted" end)
    # the deploy: point the config at the new binary while the turn runs, and nag
    Application.put_env(:polianka, :jcode_bin, new_bin)
    for _ <- 1..5, do: (Server.check_binary(id); Process.sleep(100))
    i = Server.info(id)
    IO.puts("MIDTURN swaps=#{i.swaps} status=#{i.status}")
    if i.swaps != 0, do: (IO.puts("SWAPPED_MID_TURN"); System.halt(4))
    loop.(loop, fn ev -> ev["ev"] == "turn_done" end)
    IO.puts("TURN1_DONE swaps=#{Server.info(id).swaps}")
    ok = wait.(fn -> match?(%{swaps: 1, status: :idle}, (try do Server.info(id) catch _, _ -> nil end)) end, 60_000)
    if !ok, do: (IO.puts("NO_SWAP #{inspect(Server.info(id))}"); System.halt(5))
    launched = Polianka.Jcode.Daemon.launched_bin_id(opts[:run])
    IO.puts("SWAPPED_AT_IDLE launched_new=#{launched == Polianka.Jcode.Daemon.bin_id(new_bin)}")
    spawn(fn -> IO.puts("SEND2 #{inspect(Server.send_message(id, "hello after-swap"))}") end)
    loop.(loop, fn ev -> ev["ev"] == "turn_done" end)
    IO.puts("DONE #{inspect(Server.info(id))}")
    System.halt(0)

  "b" ->
    # done when a turn ends after the wake for the slept-and-finished bash
    # (`bg-done` in its output) was delivered; an earlier wake can come from
    # jcode auto-backgrounding the gated call itself (gate wait counts to 3 s)
    loop.(loop, fn ev -> ev["ev"] == "wake_requested" and String.contains?(ev["notification"] || "", "bg-done") end)
    IO.puts("WAKE")
    loop.(loop, fn ev -> ev["ev"] == "turn_done" end)
    IO.puts("DONE #{inspect(Server.info(id))}")
    System.halt(0)
end
