defmodule Polianka.Metrics do
  @moduledoc "Spike metrics: gate latencies and session events in a public ETS table, dumped as JSON lines."
  def init, do: :ets.new(:pe_metrics, [:named_table, :public, :duplicate_bag, write_concurrency: true])
  def gate(sid, kind, us), do: :ets.insert(:pe_metrics, {{:gate, sid}, kind, us, System.os_time(:millisecond)})
  def event(sid, what, data), do: :ets.insert(:pe_metrics, {{:event, sid}, what, data, System.os_time(:millisecond)})
  def stream(sid, %{"ev" => ev} = e) when ev in ["text_delta"], do: :ets.insert(:pe_metrics, {{:text, sid}, e["text"], 0, System.os_time(:millisecond)})
  def stream(sid, %{"ev" => ev} = e), do: :ets.insert(:pe_metrics, {{:ev, sid}, ev, Map.delete(e, "session_id"), System.os_time(:millisecond)})
  def stream(_, _), do: :ok
  def all(key), do: :ets.lookup(:pe_metrics, key)
  def gate_us(sid), do: for({_, _, us, _} <- all({:gate, sid}), do: us)
  def text(sid), do: all({:text, sid}) |> Enum.map_join(fn {_, t, _, _} -> t end)
  def evs(sid), do: for({_, ev, d, ts} <- all({:ev, sid}), do: {ev, d, ts})
  def reset, do: :ets.delete_all_objects(:pe_metrics)

  def pct(list, p) do
    s = Enum.sort(list)
    case s do
      [] -> nil
      _ -> Enum.at(s, min(length(s) - 1, trunc(Float.ceil(p / 100 * length(s))) - 1))
    end
  end
end
