# §12 step 5, edge node: session F runs here with its guard; events go to the
# core through the lossy proxy. The orchestrator partitions the link for 30 s
# when it sees var/spike/step5.partition-request.
alias Polianka.{Spike, Metrics}
alias Polianka.Session.Server
{:ok, _} = Polianka.Edge.Link.start_link(edge: "edge1", port: String.to_integer(System.get_env("PE_PROXY_PORT", "18951")))
File.rm_rf!(Path.join(Spike.root(), "H"))
Spike.start("H")
:ok = Server.send_message("H", "loop 100")
Spike.wait_turns("H", 1, 120_000)
before = Spike.stats(Metrics.gate_us("H"))
:ets.match_delete(:pe_metrics, {{:gate, "H"}, :_, :_, :_})
File.write!("var/spike/step5.partition-request", "")
Spike.wait(fn -> File.exists?("var/spike/step5.partitioned") end, 10_000)
t_part = System.monotonic_time(:millisecond)
:ok = Server.send_message("H", "text 200 40")
:ok = Server.send_message("H", "loop 100")
Spike.wait_turns("H", 3, 120_000)
t_done = System.monotonic_time(:millisecond) - t_part
during = Spike.stats(Metrics.gate_us("H"))
link_mid = Polianka.Edge.Link.stats()
Spike.wait(fn -> Polianka.Edge.Link.outbox_size() == 0 end, 120_000, 200)
t_drain = System.monotonic_time(:millisecond) - t_part
File.write!("var/spike/step5-edge-F.txt", Metrics.text("H"))
res = %{step: 5, guard_with_link_200ms_rtt: before, guard_during_partition: during,
  turns_done_ms_after_partition_start: t_done, partition_ms: 30_000, link_during: link_mid,
  outbox_drained_ms_after_partition_start: t_drain, link_after: Polianka.Edge.Link.stats()}
IO.puts(JSON.encode!(res))
Spike.report("var/spike/step5-edge.json", res)
