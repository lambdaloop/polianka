# One node of the relaunch e2e (run by relaunch_test.exs):
#   mix run --no-start --no-compile e2e/relaunch/node.exs DIR LLM_PORT
# Mid-turn (bg task running) the jcode daemon is SIGKILLed (Daemon.kill of the run dir);
# the node lives on. Events go to DIR/events-r.jsonl.
[dir, port] = System.argv()
phase = "r"
{:ok, _} = Application.ensure_all_started(:logger)
for app <- [:crypto, :ssl], do: Application.ensure_all_started(app)
{:ok, _} = Registry.start_link(keys: :unique, name: Polianka.Registry)
{:ok, _} = Task.Supervisor.start_link(name: Polianka.Tasks)
{:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
{:ok, _} = Supervisor.start_link([{Phoenix.PubSub, name: Polianka.PubSub}], strategy: :one_for_one)
{:ok, _} = DynamicSupervisor.start_link(name: Polianka.Sessions, strategy: :one_for_one)

id = "relaunch"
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
# the node page topic: survives Session.Server restarts, unlike Server.subscribe/1
:ok = Phoenix.PubSub.subscribe(Polianka.PubSub, "node:" <> id)
IO.puts("CONNECTED #{inspect(Server.info(id))}")
log = fn ev -> IO.binwrite(out, JSON.encode!(Map.put(ev, "t_ms", System.os_time(:millisecond))) <> "\n") end

loop = fn loop, until ->
  receive do
    {:stream, _, ev} ->
      log.(ev)
      if until.(ev), do: ev, else: loop.(loop, until)
  after 90_000 -> IO.puts("TIMEOUT"); System.halt(3)
  end
end


state_file = Path.join(home, "polianka-session.#{id}.json")
read_state = fn -> with {:ok, b} <- File.read(state_file), {:ok, m} <- JSON.decode(b), do: m, else: (_ -> %{}) end
run = opts[:run]
secs = System.get_env("RL_BG_SECS", "60")
# turn 1: plain, so the session has a cost before the kill
spawn(fn -> IO.puts("SEND0 #{inspect(Server.send_message(id, "hello"))}") end)
loop.(loop, fn ev -> ev["ev"] == "turn_done" end)
jsid = Server.info(id).jsid
# turn 2 starts a background task and ends; turn 3 is in flight (the LLM sleeps) at the kill
spawn(fn -> IO.puts("SEND #{inspect(Server.send_message(id, "bg #{secs}"))}") end)
loop.(loop, fn ev -> ev["ev"] == "turn_done" end)
wait.(fn -> read_state.()["bg"] not in [nil, []] end, 10_000)
spawn(fn -> IO.puts("SEND1 #{inspect(Server.send_message(id, "sleep 20"))}") end)
loop.(loop, fn ev -> ev["ev"] == "message_accepted" end)
Process.sleep(1_000)
before = read_state.()
IO.puts("BEFORE " <> JSON.encode!(%{jsid: jsid, bg: before["bg"], cost: before["cost"], working: before["working"]}))
server_pid = GenServer.whereis(Polianka.Session.Server.via(id))
daemon_pids = Polianka.Jcode.Daemon.procs(run)
killed = Polianka.Jcode.Daemon.kill(run)
IO.puts("KILLED #{length(killed)} of #{length(daemon_pids)}")
# relaunch: turn_failed, the resume follow-up turn, then idle
loop.(loop, fn ev -> ev["ev"] == "turn_done" end)
ok = wait.(fn -> match?(%{status: :idle}, (try do Server.info(id) catch _, _ -> nil end)) end, 30_000)
info = Server.info(id)
after_ = read_state.()
IO.puts("AFTER " <> JSON.encode!(%{jsid: info.jsid, idle: ok == true, bg: after_["bg"], cost: after_["cost"], follow_ups: after_["follow_ups"],
  new_daemon: Polianka.Jcode.Daemon.procs(run) -- daemon_pids != [],
  server_restarted: GenServer.whereis(Polianka.Session.Server.via(id)) != server_pid}))
# the next turn completes
spawn(fn -> IO.puts("SEND2 #{inspect(Server.send_message(id, "hello again"))}") end)
loop.(loop, fn ev -> ev["ev"] == "turn_done" end)
Process.sleep(500)
IO.puts("DONE #{inspect(Server.info(id))}")
Polianka.Jcode.Daemon.reap(run)
System.halt(0)
