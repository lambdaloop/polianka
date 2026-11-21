# §12 step 4: two clients. A second client attaches to session E's daemon
# while this node stays attached. Mid-turn, the node sends another message:
# it must queue as a follow-up (no abort). Both clients see the same stream.
alias Polianka.{Spike, Metrics}
alias Polianka.Session.Server
File.rm_rf!(Path.join(Spike.root(), "E"))
Spike.start("E")
%{jsid: jsid, run: run} = Server.info("E")
out = Path.expand("var/spike/step4-client2.json")
File.rm(out)
port = Port.open({:spawn_executable, System.find_executable("python3")},
  [:binary, :exit_status, args: ["spike/attach_client.py", Path.join(run, "jcode-api.sock"), jsid, out, "40"]])
Process.sleep(1500)
:ok = Server.send_message("E", "text 120 40")
Process.sleep(2000)
t_mid = System.os_time(:millisecond)
:ok = Server.send_message("E", "text 7")
Spike.wait_turns("E", 2, 60_000)
receive do {^port, {:exit_status, _}} -> :ok after 45_000 -> :timeout end
c2 = JSON.decode!(File.read!(out))
node_evs = Metrics.evs("E") |> Enum.map(&elem(&1, 0))
node_text = Metrics.text("E")
c2_text = c2["text"] |> Map.values() |> Enum.join()
stopped = Enum.count(node_evs, &(&1 in ["turn_stopped"]))
res = %{step: 4, node_turns: Spike.turns("E"), turn_stopped_events: stopped, second_message_sent_ms: t_mid,
  node_text_words: length(String.split(node_text)), client2_text_words: length(String.split(c2_text)),
  same_text: String.replace(node_text, ~r/\s/, "") == String.replace(c2_text, ~r/\s/, ""),
  client2_turn_done: Enum.count(c2["events"], &(&1 == "turn_done")),
  pass: Spike.turns("E") == 2 and stopped == 0 and String.replace(node_text, ~r/\s/, "") == String.replace(c2_text, ~r/\s/, "")}
IO.puts(JSON.encode!(res))
Spike.report("var/spike/step4.json", res)
