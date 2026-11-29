defmodule Polianka.Edge.Runtime.RootsWatches do
  @moduledoc """
  Watch restore at hosts start for the edge runtime: reads the topic's watches, guards and wakes (from the
  runtime's `:watch_rows` function or the core, retrying while the topic replays) and hands them to
  Polianka.Watches. Split out of Roots, which delegates the public entry points.
  """
  require Logger
  alias Polianka.Edge.Runtime.Hosts

  defp restore_rows(topic, hub, ws, gs, wk) do
    wk = Enum.filter(wk || [], &(&1["state"] in ["queued", "held"]))
    armed = Enum.count(ws || [], &(&1["state"] in ["armed", nil]))

    if hub && (ws != [] or gs != [] or wk != []) do
      r =
        try do
          Polianka.Watches.restore(hub, ws || [], gs || [], wk)
        catch
          k, e -> {:error, {k, e}}
        end

      c =
        try do
          Polianka.Watches.carryover(hub)
        catch
          _, _ -> nil
        end

      counts = if is_map(c), do: Map.take(c, [:started, :converted, :closed, :failed]), else: r

      Logger.info(
        "edge runtime: watches carried over for #{topic}: #{length(ws || [])} rows (#{armed} live), #{length(gs || [])} guards, #{length(wk)} wakes -> #{inspect(counts)}"
      )

      r
    end
  end

  defp read_rows(_topic, f) when is_function(f, 1) do
    with {:ok, w} <- fn_rows(f, "watches"),
         {:ok, g} <- fn_rows(f, "watch_guards"),
         {:ok, k} <- fn_rows(f, "watch_wakes"),
         do: {:ok, {w, g, k}}
  end

  defp read_rows(_topic, {w, g}), do: {:ok, {w, g, []}}

  defp read_rows(topic, _rows) do
    with {:ok, w} <- topic_rows_strict(topic, "watches"),
         {:ok, g} <- topic_rows_strict(topic, "watch_guards"),
         {:ok, k} <- topic_rows_strict(topic, "watch_wakes"),
         do: {:ok, {w, g, k}}
  end

  @doc false
  def restore_watches(topic, rows, try_n \\ 1) do
    # the hub is resolved after the rows are read and again on every retry: a hub that restarted
    # while the topic replayed would otherwise be restored into through its dead pid
    case read_rows(topic, rows) |> with_hub(topic) do
      {:ok, hub, {ws, gs, wk}} ->
        restore_rows(topic, hub, ws, gs, wk)

      e ->
        # the topic is still replaying at boot: never give up silently, a watch that is not
        # restored never checks again
        if try_n < 40 do
          Logger.info("edge runtime: watches for #{topic} not read yet (#{inspect(e, limit: 3)}), retry #{try_n}")
          base = Polianka.Config.get(:watch_restore_retry_ms)
          Process.sleep(min(try_n * base, 15_000))
          restore_watches(topic, rows, try_n + 1)
        else
          Logger.warning("edge runtime: watches for #{topic} never restored: #{inspect(e, limit: 3)}")
          e
        end
    end
  end

  defp with_hub({:ok, {ws, gs, wk} = rows}, topic) do
    case Hosts.watches(topic) do
      nil when ws != [] or gs != [] or wk != [] -> {:error, :no_watch_hub}
      hub -> {:ok, hub, rows}
    end
  end

  defp with_hub(e, _topic), do: e

  @doc false
  def fn_rows(f, kind) do
    case f.(kind) do
      l when is_list(l) -> {:ok, l}
      {:ok, l} when is_list(l) -> {:ok, l}
      nil -> {:ok, []}
      e -> {:error, e}
    end
  end

  @doc false
  # core in this node: read the topic directly, else over the edge link (Polianka.Locality)
  def topic_rows_strict(topic, kind), do: Polianka.Locality.topic_rows(topic, kind)
end
