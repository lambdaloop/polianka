# §12 step 3: hot load. Load a new Guard module version into the running node
# while session D stays connected; the next gated call uses the new rule, with
# no reconnect (same session pid, same socket, no conn_closed event).
alias Polianka.{Spike, Metrics}
alias Polianka.Session.Server
File.rm_rf!(Path.join(Spike.root(), "D"))
pid = Spike.start("D")
sock_before = :sys.get_state(pid).sock
:ok = Server.send_message("D", "loop 3")
Spike.wait_turns("D", 1, 60_000)
blocked_v1 = for {"tool_done", %{"error" => e}, _} <- Metrics.evs("D"), e != nil, do: e
v1 = Polianka.Guard.version()

# New version: same module, adds a rule blocking `echo 2`. Compile + load in place,
# the way a release hot upgrade loads a changed beam (old code kept as :old).
src = File.read!("lib/polianka/guard.ex")
  |> String.replace("@version 1", "@version 2")
  |> String.replace(~s|Regex.match?(~r/\\bgit\\s+push\\b/, cmd) -> {:block, "git push needs Lili"}|,
       ~s|Regex.match?(~r/\\bgit\\s+push\\b/, cmd) -> {:block, "git push needs Lili"}\n      Regex.match?(~r/^echo 2$/, String.trim(cmd)) -> {:block, "v2 rule: echo 2 is blocked"}|)
true = String.contains?(src, "v2 rule")
t0 = System.monotonic_time(:microsecond)
[{Polianka.Guard, bin}] = Code.compile_string(src, "lib/polianka/guard.ex")
load_us = System.monotonic_time(:microsecond) - t0
v2 = Polianka.Guard.version()
_ = bin
:ok = Server.send_message("D", "loop 3")
Spike.wait_turns("D", 2, 60_000)
dones = for {"tool_done", d, _} <- Metrics.evs("D"), do: {d["output"] |> to_string() |> String.slice(0, 80), d["error"]}
blocked_v2 = for {_, e} <- dones, e != nil, do: e
same_pid = Registry.lookup(Polianka.Registry, {:session, "D"}) == [{pid, nil}]
same_sock = :sys.get_state(pid).sock == sock_before
closed = Metrics.all({:event, "D"}) |> Enum.count(fn {_, w, _, _} -> w == :conn_closed end)
res = %{step: 3, guard_before: v1, guard_after: v2, compile_and_load_us: load_us, blocked_before: blocked_v1,
  tool_done_after: Enum.map(dones, &Tuple.to_list/1), same_session_pid: same_pid, same_socket: same_sock, conn_closed_events: closed,
  pass: v1 == 1 and v2 == 2 and blocked_v1 == [] and same_pid and same_sock and closed == 0 and
    Enum.any?(dones, fn {o, e} -> String.contains?("#{o}#{e}", "v2 rule") end)}
IO.puts(JSON.encode!(res))
Spike.report("var/spike/step3.json", res)
