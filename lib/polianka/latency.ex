defmodule Polianka.Latency do
  @moduledoc """
  Streaming latency probe. An event carries its ULID `"id"` from `EdgeLink.Client.publish` to the page
  (the id is kept by Core, Topic.Server and the PubSub message). Each hop calls `mark(hop, id)`; the time
  since the previous mark of the same id is that hop's sample. Hops, in order:

      session_in -> client_pub -> core_recv -> commit -> fold -> pubsub -> liveview

  `session_in` is the stamp (no sample). The last 2000 samples per hop live in ETS; `report/0` gives
  p50/p99 per hop for the Health report and `dump/1` appends one JSON line to var/parity/latency.jsonl.
  Switch off with `config :polianka, latency_probe: false`. A text_delta batch coalesced in the client
  keeps the first delta's id, so the later ids of a batch simply never reach a later hop (swept by size).
  """

  alias Polianka.Persist.Raw
  @hops ~w(client_pub core_recv commit fold pubsub liveview)a
  @ring 2000
  @seen_cap 50_000
  @tab :polianka_latency

  def hops, do: [:session_in | @hops]

  def init do
    if :ets.whereis(@tab) == :undefined do
      :ets.new(@tab, [:named_table, :public, :set, write_concurrency: true])
    end

    :ok
  end

  def enabled?, do: Polianka.Config.get(:latency_probe) and :ets.whereis(@tab) != :undefined

  @doc "Stamp the start of an event's trip."
  def start(id) when is_binary(id) do
    if enabled?() do
      if :ets.info(@tab, :size) > @seen_cap, do: :ets.match_delete(@tab, {{:seen, :_}, :_})
      :ets.insert(@tab, {{:seen, id}, now()})
    end

    :ok
  end

  def start(_), do: :ok

  @doc "Record `hop` for the event `id` (or each event of a list): the time since its previous mark."
  def mark(hop, ids) when is_list(ids), do: Enum.each(ids, &mark(hop, &1))

  def mark(hop, %{"id" => id}), do: mark(hop, id)

  def mark(hop, id) when is_binary(id) and hop in @hops do
    if enabled?() do
      t = now()

      case :ets.lookup(@tab, {:seen, id}) do
        [{_, prev}] ->
          sample(hop, t - prev)
          if hop == :liveview, do: :ets.delete(@tab, {:seen, id}), else: :ets.insert(@tab, {{:seen, id}, t})

        [] ->
          :ok
      end
    end

    :ok
  end

  def mark(_, _), do: :ok

  defp sample(hop, us) do
    n = :ets.update_counter(@tab, {:n, hop}, 1, {{:n, hop}, 0})
    :ets.insert(@tab, {{:s, hop, rem(n, @ring)}, us})
  end

  defp now, do: System.monotonic_time(:microsecond)

  @doc "`%{hop => %{n:, p50_ms:, p99_ms:}}` over the retained samples."
  def report do
    if :ets.whereis(@tab) == :undefined do
      %{}
    else
      for hop <- @hops, into: %{} do
        xs = :ets.match(@tab, {{:s, hop, :_}, :"$1"}) |> List.flatten() |> Enum.sort()
        {hop, %{n: length(xs), p50_ms: pct(xs, 50), p99_ms: pct(xs, 99)}}
      end
    end
  end

  defp pct([], _), do: nil
  defp pct(xs, p), do: Float.round(Enum.at(xs, min(length(xs) - 1, div(length(xs) * p, 100))) / 1000, 3)

  def reset do
    if :ets.whereis(@tab) != :undefined, do: :ets.delete_all_objects(@tab)
    :ok
  end

  @doc "Append the current report as one JSON line to `path`."
  def dump(path, extra \\ %{}) do
    File.mkdir_p!(Path.dirname(path))
    line = Map.merge(%{at: DateTime.utc_now() |> DateTime.to_iso8601(), hops: report()}, extra)
    Raw.append!(:log, path, JSON.encode!(line) <> "\n")
  end
end
