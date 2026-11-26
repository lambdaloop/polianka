defmodule Polianka.Root.Wakes do
  @moduledoc "Manager wake budget (port of runtime/wakes.ts). Pure: recs is a list of %{\"at\",\"source\",\"detail\"}; caller persists `%{\"wakes\" => recs}`."
  alias Polianka.Root.Text

  @window_ms 14 * 3_600_000
  @budget 6
  @keep_ms 7 * 86_400_000

  def window_ms, do: @window_ms
  def budget, do: @budget

  @doc "Record one wake. Returns {count_in_window, log_line, recs}."
  def record(recs, source, detail, now) do
    recs =
      (recs ++ [%{"at" => Text.iso(now), "source" => source, "detail" => Text.js_slice(detail, 200)}])
      |> Enum.filter(&within(&1, now, @keep_ms))
      |> Enum.take(-200)

    n = count(recs, now)

    log =
      "manager wake ##{n} in 14h (budget #{@budget}) · #{source}: #{Text.js_slice(detail, 120)}#{if n > @budget, do: " · OVER BUDGET", else: ""}"

    {n, log, recs}
  end

  def count(recs, now, window \\ @window_ms), do: Enum.count(recs, &within(&1, now, window))

  @doc "Counts per source within the window, as an ordered list of {source, n} (first-seen order)."
  def by_source(recs, now) do
    recs
    |> Enum.filter(&within(&1, now, @window_ms))
    |> Enum.reduce([], fn r, acc ->
      if List.keymember?(acc, r["source"], 0),
        do: List.keyreplace(acc, r["source"], 0, {r["source"], elem(List.keyfind(acc, r["source"], 0), 1) + 1}),
        else: acc ++ [{r["source"], 1}]
    end)
  end

  # NaN in JS makes every comparison false: an unparsable "at" is never in a window
  defp within(r, now, w) do
    case Text.parse_iso_ms(r["at"]) do
      nil -> false
      t -> now - t <= w
    end
  end
end
