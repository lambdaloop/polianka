defmodule Polianka.Commands.Stuck do
  @moduledoc """
  Commands that stay non-terminal longer than five minutes, counted by waiting reason (the projection state).
  The topic server feeds `note/2` from its command tick; `Polianka.Health` shows `report/0` and a warning
  per reason, and `[:polianka, :commands, :stuck]` telemetry carries the counts.
  """
  alias Polianka.Projection

  @terminal ~w(done failed dead expired cancelled)
  @threshold_ms 5 * 60_000

  @doc "Counts of non-terminal commands older than `threshold_ms`, by state. `now_ms` is wall-clock milliseconds."
  @spec summarize(map(), integer(), integer()) :: %{String.t() => non_neg_integer()}
  def summarize(proj, now_ms \\ System.os_time(:millisecond), threshold_ms \\ @threshold_ms) do
    for row <- Projection.rows(proj, "commands"),
        row["state"] not in @terminal,
        age = age_ms(row, now_ms),
        is_integer(age) and age >= threshold_ms,
        reduce: %{} do
      acc -> Map.update(acc, row["state"] || "unknown", 1, &(&1 + 1))
    end
  end

  defp age_ms(row, now_ms) do
    case DateTime.from_iso8601(to_string(row["created_at"])) do
      {:ok, t, _} -> now_ms - DateTime.to_unix(t, :millisecond)
      _ -> nil
    end
  end

  @doc "Record a topic's current counts (empty map clears) and emit telemetry."
  def note(topic, counts) do
    if counts == %{},
      do: :persistent_term.erase({__MODULE__, topic}),
      else: :persistent_term.put({__MODULE__, topic}, counts)

    :telemetry.execute([:polianka, :commands, :stuck], %{count: counts |> Map.values() |> Enum.sum()}, %{
      topic: topic,
      by_reason: counts
    })

    :ok
  end

  @doc "All topics with stuck commands: `%{topic => %{reason => n}}`."
  def report do
    for {{__MODULE__, topic}, counts} <- :persistent_term.get(), into: %{}, do: {topic, counts}
  end

  def warnings do
    for {topic, counts} <- report(),
        {reason, n} <- counts,
        do: %{topic: topic, warning: "#{n} command(s) stuck in #{reason} for more than 5 min"}
  end
end
