defmodule Polianka.Records.Monitors.Slow do
  @moduledoc """
  Slow reads for the monitors page (spec c15 s2.5): reads `slow.log` (+ `.1`, `.2`, written by `Polianka.SlowLog`)
  and sums the last day per kind: count, max ms and cap hits (a call at or over the page read cap, 2 s, counts as a
  failure).
  """

  @cap_ms 2_000

  @doc "`%{kind => %{n, max_ms, cap_hits}}` for lines newer than `window_ms` in `dir`'s slow logs."
  def summary(dir, window_ms \\ 86_400_000, now \\ System.system_time(:millisecond))
  def summary(nil, _window_ms, _now), do: %{}

  def summary(dir, window_ms, now) do
    since = now - window_ms

    ["slow.log.2", "slow.log.1", "slow.log"]
    |> Enum.flat_map(&lines(Path.join(dir, &1)))
    |> Enum.flat_map(&parse(&1, since))
    |> Enum.group_by(& &1.kind, & &1.ms)
    |> Map.new(fn {kind, ms} ->
      {kind, %{n: length(ms), max_ms: Enum.max(ms), cap_hits: Enum.count(ms, &(&1 >= @cap_ms))}}
    end)
  end

  defp lines(file) do
    case File.read(file) do
      {:ok, body} -> String.split(body, "\n", trim: true)
      _ -> []
    end
  end

  defp parse(line, since) do
    with {:ok, %{"at" => at, "kind" => kind, "ms" => ms}} when is_number(ms) <- JSON.decode(line),
         {:ok, t, _} <- DateTime.from_iso8601(at),
         true <- DateTime.to_unix(t, :millisecond) >= since do
      [%{kind: kind, ms: ms}]
    else
      _ -> []
    end
  end
end
