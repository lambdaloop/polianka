# mix run scripts/bench_topic_reads.exs <topic_id> [node_id]  (run against a TEST/copy node, never the live core.db)
# Prints ms per call: GenServer.call path (cold: cache cleared each iteration) vs ETS path.
[topic | rest] = System.argv()
node = List.first(rest)
n = 50
time = fn f -> {us, _} = :timer.tc(fn -> for _ <- 1..n, do: f.() end); Float.round(us / n / 1000, 3) end
clear = fn -> with [{_, tab}] <- Registry.lookup(Polianka.Registry, {:topic_ets, topic}), do: :ets.delete_all_objects(tab) end
cases = [{"rows sessions", fn -> Polianka.Topic.rows(topic, "sessions") end},
         {"slim_rows sessions", fn -> Polianka.Topic.slim_rows(topic, "sessions") end}] ++
        if(node, do: [{"row sessions/node", fn -> Polianka.Topic.row(topic, "sessions", node) end}], else: [])
for {name, f} <- cases do
  before = time.(fn -> clear.(); f.() end)
  f.()
  after_ = time.(f)
  IO.puts("#{name}: before(call) #{before} ms  after(ets) #{after_} ms")
end
