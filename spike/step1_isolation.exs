# §12 step 1: isolation. Session A's process is blocked for 60 s while it has
# a gate call pending; session B runs 200 non-git and 200 edit (tracked-check
# on NFS) gated calls at the same time. B's decision latency must stay low.
alias Polianka.{Spike, Metrics}
alias Polianka.Session.Server
Metrics.reset()
Spike.start("A")
Spike.start("B")
IO.puts("sessions up")

# Baseline for B alone.
Server.send_message("B", "loop 50")
Spike.wait_turns("B", 1, 120_000)
base = Spike.stats(Metrics.gate_us("B"))
Metrics.reset()

# A starts a gated loop; suspend A's process for 60 s mid-turn.
Server.send_message("A", "loop 30")
Process.sleep(1_500)
[{a, _}] = Registry.lookup(Polianka.Registry, {:session, "A"})
:sys.suspend(a)
t_susp = System.monotonic_time(:millisecond)
IO.puts("A suspended")

t0 = System.monotonic_time(:millisecond)
Server.send_message("B", "loop 200")
Spike.wait_turns("B", 2, 120_000)
plain = Spike.stats(for {_, :plain, us, _} <- Metrics.all({:gate, "B"}), do: us)
t1 = System.monotonic_time(:millisecond)
Server.send_message("B", "loop 200 edit")
Spike.wait_turns("B", 3, 180_000)
edits = Spike.stats(for {_, :tracked, us, _} <- Metrics.all({:gate, "B"}), do: us)
t2 = System.monotonic_time(:millisecond)
susp_left = 60_000 - (t2 - t_susp)
if susp_left > 0, do: Process.sleep(susp_left)
:sys.resume(a)
IO.puts("A resumed after #{System.monotonic_time(:millisecond) - t_susp} ms")
Spike.wait_turns("A", 1, 180_000)
a_gates = length(Metrics.gate_us("A"))

res = %{step: 1, baseline_b: base, b_plain_during_a_block: plain, b_edits_tracked_nfs_during_a_block: edits,
  b_plain_wall_ms: t1 - t0, b_edit_wall_ms: t2 - t1, a_blocked_ms: System.monotonic_time(:millisecond) - t_susp,
  a_turn_completed: Spike.turns("A") >= 1, a_gate_calls: a_gates,
  pass: plain.p99_ms < 50 and edits.p99_ms < 150 and Spike.turns("A") >= 1}
IO.puts(JSON.encode!(res))
Spike.report("var/spike/step1.json", res)
