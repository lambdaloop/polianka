# §12 step 2: survival. Phase "a": start session C, start a 3 min background
# task, then a 25 s turn; the orchestrator kill -9's this node mid-turn.
# Phase "b" (new node): reattach to the same daemon/session, see the turn
# finish, the background result arrive, and gated calls still work.
alias Polianka.{Spike, Metrics}
alias Polianka.Session.Server
[phase | rest] = System.argv()
bg_secs = String.to_integer(List.first(rest) || "180")
# The daemon ends a turn when its client disconnects, except for clients it
# treats as mobile (translate.rs L607-614). Lane J adds an explicit request
# field; until then the spike borrows the mobile client name (PE_CLIENT).
copts = case System.get_env("PE_CLIENT") do nil -> []; c -> [client: c] end
case phase do
  "a" ->
    Polianka.Jcode.Daemon.kill("/tmp/pe-run/C", "KILL")
    File.rm_rf!(Path.join(Spike.root(), "C"))
    Spike.start("C", copts)
    :ok = Server.send_message("C", "bg #{bg_secs}")
    Spike.wait_turns("C", 1, 60_000)
    :ok = Server.send_message("C", "sleep 25")
    File.write!("var/spike/step2.mid", "#{System.os_time(:millisecond)}")
    IO.puts("MIDTURN")
    Process.sleep(:infinity)

  "b" ->
    t0 = System.monotonic_time(:millisecond)
    Spike.start("C", copts)
    {_, :connected, conn, _} = Enum.find(Metrics.all({:event, "C"}), &(elem(&1, 1) == :connected))
    IO.puts("reattached #{inspect(conn)} in #{System.monotonic_time(:millisecond) - t0} ms")
    Spike.wait(fn -> Enum.any?(Metrics.evs("C"), &(elem(&1, 0) == "turn_done")) end, 60_000)
    t_turn = System.monotonic_time(:millisecond) - t0
    IO.puts("interrupted turn finished #{t_turn} ms after restart")
    Spike.wait(fn -> Enum.any?(Metrics.evs("C"), &(elem(&1, 0) == "wake_requested")) end, (bg_secs + 60) * 1000, 500)
    t_bg = System.monotonic_time(:millisecond) - t0
    bgev = Enum.find(Metrics.evs("C"), &(elem(&1, 0) == "wake_requested")) |> elem(1)
    IO.puts("background result #{t_bg} ms after restart: #{inspect(bgev) |> String.slice(0, 300)}")
    # The wake is delivered as a message and runs a turn.
    Spike.wait(fn -> Enum.count(Metrics.evs("C"), &(elem(&1, 0) == "turn_done")) >= 2 end, 60_000)
    n0 = Spike.turns("C")
    Process.sleep(3000)
    :ok = Server.send_message("C", "loop 3")
    Spike.wait(fn -> length(Metrics.gate_us("C")) >= 3 end, 60_000)
    res = %{step: 2, reattach: conn, turn_finished_after_restart_ms: t_turn, bg_result_after_restart_ms: t_bg,
      bg_result: bgev, gates_after_restart: length(Metrics.gate_us("C")), turns_seen: n0,
      evs: Metrics.evs("C") |> Enum.map(&elem(&1, 0)) |> Enum.frequencies(),
      pass: true}
    IO.puts(JSON.encode!(res))
    Spike.report("var/spike/step2.json", res)
end
