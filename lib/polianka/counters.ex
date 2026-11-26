defmodule Polianka.Counters do
  @moduledoc """
  Counts of fallbacks and crashes that would otherwise pass silently.

  A fallback site calls `fallback(site, reason)` (or `crash/2`). That emits
  `[:polianka, :fallback]` or `[:polianka, :crash]` telemetry (`[:polianka, :parse, :error]` with `kind` and `key`
  from `Polianka.Boundary.Parse` is counted as kind `:parse_error`, site `"<kind>:<key>"`). A handler attached
  on first use counts each event per site in a public ETS table, along with the
  last reason and the times of the recent ones. `Polianka.Health.report/0`
  shows the counts under `counters` and adds a warning to `warnings` (the hub
  alert) when a site passes `threshold/0` events in `window_s/0` seconds.

  The table lives in a parked process, like `Polianka.Health.Signals`, so adding
  this module needs no supervisor change and a hot reload can load it.
  """
  @tab :polianka_counters
  @handler "polianka-counters"
  @events [[:polianka, :fallback], [:polianka, :crash], [:polianka, :parse, :error]]
  @keep 200

  @doc "A silent fallback was taken at `site`; `reason` is anything inspectable."
  def fallback(site, reason \\ nil), do: emit(:fallback, site, reason)

  @doc "A crash was caught at `site` instead of propagating."
  def crash(site, reason \\ nil), do: emit(:crash, site, reason)

  defp emit(kind, site, reason) do
    ensure()
    :telemetry.execute([:polianka, kind], %{count: 1}, %{site: site, reason: reason})
    :ok
  end

  @doc "Telemetry handler: count the event."
  def handle([:polianka, :parse, :error], _m, %{kind: kind, key: key}, _cfg),
    do: handle([:polianka, :parse_error], %{}, %{site: "#{kind}:#{key}", reason: key}, nil)

  def handle([:polianka, kind], _m, %{site: site} = meta, _cfg) do
    now = System.os_time(:second)
    key = {kind, site}
    tab = table()

    {total, recent} =
      case :ets.lookup(tab, key) do
        [{_, total, _last, recent}] -> {total, recent}
        _ -> {0, []}
      end

    :ets.insert(
      tab,
      {key, total + 1, inspect(meta[:reason], limit: 8, printable_limit: 120), Enum.take([now | recent], @keep)}
    )

    :ok
  end

  @doc "Counts per `{kind, site}`: `%{{:fallback, :tool_run} => %{count: 3, last: \"...\", recent: 2}}`."
  def all(now \\ System.os_time(:second)) do
    for {{kind, site}, total, last, recent} <- :ets.tab2list(table()), into: %{} do
      {{kind, site}, %{count: total, last: last, recent: Enum.count(recent, &(now - &1 < window_s()))}}
    end
  end

  @doc "Total count for one site, any kind."
  def count(site) do
    for {{_, ^site}, total, _, _} <- :ets.tab2list(table()), reduce: 0, do: (acc -> acc + total)
  end

  @doc "Health-report shape: string keys, JSON-safe."
  def report(now \\ System.os_time(:second)) do
    for {{kind, site}, v} <- all(now), into: %{} do
      {"#{kind}:#{site}", %{"count" => v.count, "recent" => v.recent, "last" => v.last}}
    end
  end

  @doc "Hub alert lines: one per site with more than `threshold/0` events in `window_s/0`."
  def warnings(now \\ System.os_time(:second)) do
    for {{kind, site}, v} <- all(now), v.recent > threshold() do
      %{
        topic: nil,
        warning:
          "#{v.recent} #{kind}s at #{site} in the last #{div(window_s(), 60)} min (last: #{v.last}). Silent fallbacks are piling up."
      }
    end
    |> Enum.sort_by(& &1.warning)
  end

  def threshold, do: Polianka.Config.get(:counters_threshold)
  def window_s, do: Polianka.Config.get(:counters_window_s)

  def reset, do: :ets.delete_all_objects(table())

  @doc "Attach the telemetry handler (idempotent)."
  def ensure do
    case :telemetry.attach_many(@handler, @events, &__MODULE__.handle/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  defp table do
    case :ets.whereis(@tab) do
      :undefined ->
        me = self()

        pid =
          spawn(fn ->
            try do
              :ets.new(@tab, [:named_table, :public, :set])
            rescue
              ArgumentError -> :ok
            end

            send(me, {@tab, :ready})
            Process.sleep(:infinity)
          end)

        receive do
          {@tab, :ready} -> :ok
        after
          1000 -> Process.exit(pid, :kill)
        end

        @tab

      _ ->
        @tab
    end
  end
end
