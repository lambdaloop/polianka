defmodule Polianka.Edge.Tick do
  @moduledoc """
  Pure part of the manager watch tick (step 10): which sessions are probed, how one probe answer
  is classified, and when a busy manager counts as hung. The runtime keeps the timers and the state.
  """

  @doc "Ids of the sessions probed on a tick: live managers and roots that belong to a topic."
  @spec targets(map, [String.t()]) :: [String.t()]
  def targets(sessions, live),
    do:
      for(
        s <- Map.values(sessions),
        s["role"] in ["manager", "root"],
        s["status"] in live,
        is_binary(s["topic"]),
        do: s["id"]
      )

  @doc "One info call: the reply, `:slow` on a timeout, nil on any other failure (no process)."
  @spec probe(module, String.t()) :: term
  def probe(m, id) do
    m.info(id)
  catch
    :exit, {:timeout, _} -> :slow
    _, _ -> nil
  end

  @doc "All probes of a tick, in parallel: `[{id, look}]`."
  @spec looks(module, [String.t()]) :: [{String.t(), term}]
  def looks(m, targets) do
    targets
    |> Task.async_stream(fn id -> {id, probe(m, id)} end, max_concurrency: 16, timeout: :infinity, ordered: false)
    |> Enum.flat_map(fn
      {:ok, l} -> [l]
      _ -> []
    end)
  end

  @doc "Verdict of one look: `:errored`, `:slow`, `:gone` or `:healthy`."
  @spec classify(term) :: :errored | :slow | :gone | :healthy
  def classify(%{status: :errored}), do: :errored
  def classify(:slow), do: :slow
  def classify(nil), do: :gone
  def classify(_), do: :healthy

  @doc "After `n` busy looks in a row: keep waiting (`:wait`, with `:warn` on the first) or treat as hung."
  @spec slow_verdict(pos_integer, pos_integer) :: :warn | :wait | :hung
  def slow_verdict(n, limit) when n < limit, do: if(n == 1, do: :warn, else: :wait)
  def slow_verdict(_, _), do: :hung

  @doc "Whether a new probe may start: none running, or the running one is older than `stale_ms`."
  @spec due?(integer | nil, integer, pos_integer) :: boolean
  def due?(probing, now, stale_ms), do: not (is_integer(probing) and now - probing < stale_ms)
end
