defmodule Polianka.QueueSampler do
  @moduledoc """
  Which process had a long mailbox, and when: the history `Health.Sampler` does not keep. On every
  `Health.Sampler` tick (5 s) it reads `message_queue_len` of every topic server, topic edge, session
  server and topic writer registered in `Polianka.Registry`. When the longest queue is at least
  `queue_sample_min` it writes one `queue_len` line to slow.log: `ms` is that longest queue (a length,
  not milliseconds), `meta` has `over` (the number of processes at the minimum) and `top`, the `@top`
  longest as text `kind id len, ...`. Nothing is written while all queues are short.

  Stateless (no process of its own, nothing in the supervision tree), so it hot-loads: the next
  `Health.Sampler` tick picks it up. Read-only: `Process.info` on each pid, `SlowLog.note` is a cast.
  """

  @top 5

  # {kind, registry match pattern -> [id, pid]}
  @sources [
    {:topic, [{{{:topic, :"$1"}, :"$2", :_}, [], [[:"$1", :"$2"]]}]},
    {:writer, [{{{:writer, :"$1"}, :"$2", :_}, [], [[:"$1", :"$2"]]}]},
    {:session, [{{{:session, :"$1"}, :"$2", :_}, [], [[:"$1", :"$2"]]}]},
    {:topic_edge, [{{{:topic_edge, :"$1", :"$2"}, :"$3", :_}, [], [[{{:"$1", :"$2"}}, :"$3"]]}]}
  ]

  @doc "Sample every registered process now; one slow.log line when the longest queue reaches the minimum."
  def sample(min \\ Polianka.Config.get(:queue_sample_min)) do
    case summarize(entries(), min) do
      nil -> :ok
      %{max: max, over: over, top: top} -> Polianka.SlowLog.note(:queue_len, max, %{over: over, top: top_text(top)})
    end
  end

  # slow.log meta holds scalars only (anything nested is inspected): one readable string, `kind id len, ...`
  defp top_text(top), do: Enum.map_join(top, ", ", &"#{&1.kind} #{&1.id} #{&1.len}")

  @doc "`[{kind, id, queue_len}]` of every registered process that is still alive."
  def entries do
    if Process.whereis(Polianka.Registry) do
      for {kind, spec} <- @sources,
          [id, pid] <- Registry.select(Polianka.Registry, spec),
          {:message_queue_len, len} <- [Process.info(pid, :message_queue_len)],
          do: {kind, id, len}
    else
      []
    end
  end

  @doc "`%{max, over, top}` for the entries at or above `min`, or nil when none is."
  def summarize(entries, min) do
    case entries |> Enum.filter(fn {_, _, len} -> len >= min end) |> Enum.sort_by(&elem(&1, 2), :desc) do
      [] ->
        nil

      [{_, _, max} | _] = over ->
        %{
          max: max,
          over: length(over),
          top: for({kind, id, len} <- Enum.take(over, @top), do: %{kind: kind, id: inspect(id), len: len})
        }
    end
  end
end
