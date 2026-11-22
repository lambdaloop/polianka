defmodule Polianka.Root.Compact do
  @moduledoc """
  R15: context-size compaction nudge (port of ext/src/runtime/compact.ts maybeCompact). Pure.

  Polianka compacts its own sessions once they settle above `compact_at_tokens` (topic setting,
  default 150k, 0 = leave it to the model host). A compaction that could not get under the limit is
  not retried until the context grew again by a quarter of the limit. State is a plain map
  `%{"busy" => bool, "after" => tokens}` (hot-load safe).
  """

  @default 150_000
  def default, do: @default

  def instructions,
    do: "Polianka session: keep the task, decisions and why, open loops (asks, watches, running jobs/sessions with ids), result/ledger ids and file paths. Facts in the ledger can be dropped (they are re-sent)."

  @doc "The topic's compaction limit in tokens (0 = off)."
  def limit(settings) do
    v = (is_map(settings) && Map.get(settings, "compact_at_tokens", @default)) || @default
    case v do
      n when is_number(n) and n > 0 -> n
      s when is_binary(s) -> (case Integer.parse(s) do {n, _} when n > 0 -> n; _ -> 0 end)
      _ -> 0
    end
  end

  @doc "At a settled turn: `{:compact, state}` (state marked busy) or `{:skip, state}`."
  def decide(tokens, limit, state \\ %{}, idle? \\ true) do
    state = state || %{}
    cond do
      not is_number(limit) or limit <= 0 or state["busy"] == true or not idle? or not is_number(tokens) -> {:skip, state}
      tokens < max(limit, (state["after"] || 0) + limit / 4) -> {:skip, state}
      true -> {:compact, Map.put(state, "busy", true)}
    end
  end

  @doc "A compaction finished (`after` = estimated tokens after, nil on failure)."
  def done(_state, after_tokens), do: %{"busy" => false, "after" => (is_number(after_tokens) && after_tokens) || 0}
end
