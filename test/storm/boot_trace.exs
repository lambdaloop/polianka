# Boot trace: mix run --no-start test/storm/boot_trace.exs  (env: POLIANKA_ROLE, POLIANKA_DATA, ...)
# Records every store writer request (telemetry), watchdog state and warm-up progress for SECS.
secs = String.to_integer(System.get_env("TRACE_SECS", "60"))
out = System.get_env("TRACE_OUT", "/tmp/storm-trace.txt")
{:ok, _} = Application.ensure_all_started(:telemetry)
:ets.new(:trace, [:public, :named_table, :duplicate_bag])
t0 = System.monotonic_time(:millisecond)
:persistent_term.put(:trace_t0, t0)

:telemetry.attach(
  "trace",
  [:polianka, :store, :request],
  fn _, %{us: us}, m, _ ->
    :ets.insert(:trace, {System.monotonic_time(:millisecond) - :persistent_term.get(:trace_t0), us, m.req, m.sql})
  end,
  nil
)

{:ok, _} = Application.ensure_all_started(:polianka)
Polianka.EventStore.await_ready()
ready_at = System.monotonic_time(:millisecond) - t0

probe =
  Task.async(fn ->
    Enum.reduce(1..(secs * 2), {0, nil}, fn _, {miss, _} ->
      Process.sleep(500)
      w = Polianka.EventStore.Watch.state()
      ws = Polianka.Topic.Warmer.state()
      :ets.insert(:trace, {:probe, System.monotonic_time(:millisecond) - t0, w.misses, w.wedged, w.latency_ms, ws})
      {miss, ws}
    end)
  end)

Task.await(probe, :infinity)
rows = :ets.tab2list(:trace)
reqs = for {t, us, k, sql} when is_integer(t) <- rows, do: {t, us, k, sql}
probes = for {:probe, t, m, w, l, ws} <- rows, do: {t, m, w, l, ws}
sorted = Enum.sort_by(reqs, &(-elem(&1, 1)))

lines =
  [
    "store ready at #{ready_at} ms; requests: #{length(reqs)}  total busy ms: #{div(Enum.sum(Enum.map(reqs, &elem(&1, 1))), 1000)}",
    "over 200ms: #{Enum.count(reqs, &(elem(&1, 1) > 200_000))}  over 50ms: #{Enum.count(reqs, &(elem(&1, 1) > 50_000))}",
    "max misses: #{Enum.max(Enum.map(probes, &elem(&1, 1)), fn -> 0 end)}  wedged ever: #{Enum.any?(probes, &elem(&1, 2))}",
    "max probe latency: #{inspect(Enum.max(Enum.map(probes, &(elem(&1, 3) || 0)), fn -> nil end))}",
    "warmer: #{inspect(probes |> List.last() |> elem(4))}",
    "--- top 25"
  ] ++
    Enum.map(Enum.take(sorted, 25), fn {t, us, k, sql} -> "t=#{t}ms #{div(us, 1000)}ms #{k} #{sql}" end) ++
    ["--- by kind (count, total ms, max ms)"] ++
    (reqs
     |> Enum.group_by(fn {_, _, k, sql} -> {k, sql && String.slice(sql, 0, 60)} end)
     |> Enum.map(fn {k, l} ->
       {k, length(l), div(Enum.sum(Enum.map(l, &elem(&1, 1))), 1000), div(Enum.max(Enum.map(l, &elem(&1, 1))), 1000)}
     end)
     |> Enum.sort_by(&(-elem(&1, 2)))
     |> Enum.take(20)
     |> Enum.map(&inspect/1)) ++
    ["--- probes (t, misses, wedged, latency, warm done/total)"] ++
    Enum.map(probes |> Enum.sort() |> Enum.take_every(4), fn {t, m, w, l, ws} ->
      "#{t} #{m} #{w} #{inspect(l)} #{ws && "#{ws.done}/#{ws.total} fin=#{ws.finished_at != nil}"}"
    end)

File.write!(out, Enum.join(lines, "\n"))
IO.puts(Enum.join(Enum.take(lines, 40), "\n"))
System.halt(0)
