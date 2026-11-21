# §12 step 6: fault matrix, in-node cases (b-f). Case a (node kill -9) is
# step 2 phase b; case g (link partition) is step 5.
alias Polianka.{Spike, Metrics, Store}
alias Polianka.Session.Server
alias Polianka.Jcode.Daemon
require Logger

out = %{}
ms = fn -> System.monotonic_time(:millisecond) end
evs = fn sid, name -> Enum.filter(Metrics.evs(sid), &(elem(&1, 0) == name)) end
mevs = fn sid, what -> for {_, w, d, ts} <- Metrics.all({:event, sid}), w == what, do: {d, ts} end
decisions = fn sid -> for {d, _} <- mevs.(sid, :gate_decision), do: d end
for id <- ~w(D E F G H), do: File.rm_rf!(Path.join(Spike.root(), id))
db = Path.expand("var/spike/step6-events.db")
for f <- [db, db <> "-wal", db <> "-shm"], do: File.rm(f)
{:ok, _} = Store.start_link(path: db)
case_ = fn name, fun ->
  t0 = ms.()
  res = try do fun.() rescue e -> %{pass: false, error: Exception.message(e)} end
  res = Map.put(res, :secs, Float.round((ms.() - t0) / 1000, 1))
  IO.puts("#{name}: #{inspect(res)}")
  res
end

# b) daemon kill -9 mid-turn: the session restarts, launches a new daemon,
#    resumes the jcode session and reports the interrupted turn failed once.
out = Map.put(out, :b_daemon_kill, case_.("b daemon kill -9", fn ->
  Spike.start("D")
  :ok = Server.send_message("D", "sleep 20")
  Spike.wait(fn -> Spike.safe_info("D")[:status] == :working end, 30_000)
  Process.sleep(2_000)
  pid0 = Process.whereis(Polianka.Registry) && GenServer.whereis(Server.via("D"))
  t0 = ms.()
  Daemon.kill(Spike.opts("D")[:run], "KILL")
  Spike.wait(fn -> length(mevs.("D", :turn_failed)) >= 1 end, 60_000)
  t_fail = ms.() - t0
  :ok = Server.send_message("D", "loop 2")
  Spike.wait_turns("D", 1, 60_000)
  Process.sleep(3_000)
  %{pass: length(mevs.("D", :turn_failed)) == 1 and GenServer.whereis(Server.via("D")) != pid0,
    turn_failed_events: length(mevs.("D", :turn_failed)), reported_after_ms: t_fail,
    connects: length(mevs.("D", :connected)), next_turn_ok: true}
end))

# c) crash-looping session: its daemon never starts. After 5 restarts in 60 s
#    it is errored; session D keeps working meanwhile.
out = Map.put(out, :c_crash_loop, case_.("c crash loop", fn ->
  {:ok, _} = DynamicSupervisor.start_child(Polianka.Sessions, {Server, Spike.opts("E", jcode_bin: "/bin/false")})
  Spike.wait(fn -> mevs.("E", :errored) != [] end, 120_000)
  :ok = Server.send_message("D", "loop 3")
  Spike.wait_turns("D", 2, 60_000)
  %{pass: mevs.("E", :errored) != [] and Spike.safe_info("E")[:status] == :errored and Spike.safe_info("D")[:turns] >= 2,
    e_status: Spike.safe_info("E")[:status], d_turns: Spike.safe_info("D")[:turns],
    supervisor_alive: Process.alive?(Process.whereis(Polianka.Sessions))}
end))

# d) store hung 30 s: gates and turns are unaffected, events wait in the
#    session outbox and all land once the store resumes.
out = Map.put(out, :d_store_hung, case_.("d store hung", fn ->
  Spike.start("F")
  n0 = length(Metrics.gate_us("F"))
  :sys.suspend(Store)
  t0 = ms.()
  :ok = Server.send_message("F", "loop 15")
  Spike.wait_turns("F", 1, 60_000)
  t_turn = ms.() - t0
  during = Metrics.gate_us("F") |> Enum.drop(n0)
  ob = Server.outbox_size("F")
  Process.sleep(max(0, 30_000 - (ms.() - t0)))
  :sys.resume(Store)
  Spike.wait(fn -> Server.outbox_size("F") == 0 end, 20_000)
  stored = Store.count("F")
  st = Spike.stats(during)
  %{pass: t_turn < 30_000 and st.p99_ms < 50 and ob > 0 and stored >= ob,
    turn_ms_while_hung: t_turn, gate: st, outbox_while_hung: ob, stored_after: stored}
end))

# e) disk full: SQLITE_FULL -> banner, buffer, recover once space is back.
out = Map.put(out, :e_disk_full, case_.("e disk full", fn ->
  before = Store.count("F")
  Store.set_max_pages(1)
  :ok = Server.send_message("F", "text 3000 0")
  Spike.wait_turns("F", 2, 60_000)
  Spike.wait(fn -> Store.banner() != nil end, 10_000)
  banner = Store.banner()
  ob = Server.outbox_size("F")
  Store.set_max_pages(1_073_741_823)
  Spike.wait(fn -> Store.banner() == nil and Server.outbox_size("F") == 0 end, 20_000)
  %{pass: banner != nil and ob > 0 and Store.count("F") > before, banner: inspect(banner),
    outbox_while_full: ob, stored_before: before, stored_after: Store.count("F")}
end))

# f) git hung: a fake git that sleeps. The OS kills it at 5 s and the edit is
#    blocked (fail closed); another session's gates are unaffected.
out = Map.put(out, :f_git_hung, case_.("f git hung", fn ->
  fake = Path.expand("var/spike/fake-git-hang.sh")
  File.write!(fake, "#!/bin/sh\nsleep 60\n")
  File.chmod!(fake, 0o755)
  Spike.start("G", git: fake)
  :ok = Server.send_message("G", "loop 1 edit")
  n0 = length(Metrics.gate_us("D"))
  :ok = Server.send_message("D", "loop 5")
  # jcode moves a tool to the background after 3 s (gate wait included),
  # so wait for the gate decision itself, not the turn.
  Spike.wait(fn -> decisions.("G") != [] end, 20_000)
  Spike.wait_turns("D", 3, 60_000)
  blocked = Enum.filter(decisions.("G"), &match?(%{decision: "block"}, &1))
  d_gate = Spike.stats(Metrics.gate_us("D") |> Enum.drop(n0))
  slow = Enum.map(blocked, & &1.us) |> Enum.max(fn -> 0 end)
  %{pass: blocked != [] and slow >= 4_500_000 and slow < 7_000_000 and d_gate.p99_ms < 50,
    blocked: length(blocked), block_reason: (List.first(blocked) || %{})[:reason], blocked_after_ms: div(slow, 1000), other_session_gate: d_gate}
end))

out = Map.put(out, :pass, Enum.all?(Map.values(out), & &1[:pass]))
Spike.report("var/spike/step6.json", out)
IO.puts("STEP6 #{if out.pass, do: "PASS", else: "FAIL"}")
for id <- ~w(D E F G), do: (try do Daemon.kill(Spike.opts(id)[:run], "KILL") rescue _ -> :ok end)
System.halt(0)
