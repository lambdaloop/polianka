defmodule Polianka.Root.Sweep do
  @moduledoc """
  Stuck-proposal sweep (port of TS proposals.ts 84cb122: a proposal whose Start card was cancelled is
  resolved by the system, a Start that was answered but never produced a session is re-surfaced, and an
  open proposal nobody looked at is re-surfaced once). Runs from `Root.Server`'s `:sweep` timer in a task.

  `plan/3` is pure over projection rows (`proposals`, `asks`); `run/2` reads them through an MFA, emits
  `session.proposal_resolved` through another and returns the manager lines to queue.
  """
  alias Polianka.Root.Text

  # an answered Start that has not resolved the proposal after this is stuck
  @start_stuck_ms 10 * 60_000
  # an open proposal without a card (or with an unanswered one) this old is re-surfaced to the manager
  @open_stuck_ms 6 * 3600_000

  def start_stuck_ms, do: @start_stuck_ms
  def open_stuck_ms, do: @open_stuck_ms

  @doc """
  Decisions for open proposals. Returns `[{:resolve, proposal, payload} | {:resurface, proposal, key, line}]`.
  `seen` = keys already re-surfaced (`MapSet` or list); they are not repeated.
  """
  def plan(proposals, asks, now, seen \\ []) do
    asks = Map.new(asks || [], &{&1["id"], &1})
    seen = MapSet.new(seen)

    for p <- proposals || [], p["state"] == "open", d <- decide(p, asks[p["ask"]], now), not seen?(d, seen), do: d
  end

  defp seen?({:resurface, _, key, _}, seen), do: MapSet.member?(seen, key)
  defp seen?(_, _), do: false

  defp decide(p, ask, now) do
    age = fn at -> now - (Text.parse_iso_ms(at) || now) end
    name = p["name"] || p["id"]

    cond do
      ask != nil and ask["status"] in ["cancelled", "expired", "superseded"] ->
        [{:resolve, p, %{"proposal" => p["id"], "outcome" => "cancelled", "by" => "system",
                         "via" => "start card #{ask["status"]}", "ask" => ask["id"], "name" => p["name"], "version" => p["version"]}}]

      ask != nil and ask["status"] in ["answered", "closed"] and age.(ask["closed_at"] || ask["created_at"]) > @start_stuck_ms ->
        [{:resurface, p, "proposal:#{p["id"]}:start",
          "Proposal #{name} is stuck: its Start card was answered #{ago(age.(ask["closed_at"] || ask["created_at"]))} ago but no session started. Re-propose it or cancel it."}]

      age.(p["created_at"]) > @open_stuck_ms ->
        [{:resurface, p, "proposal:#{p["id"]}:open",
          "Proposal #{name} has been open #{ago(age.(p["created_at"]))} without a decision."}]

      true -> []
    end
  end

  defp ago(ms), do: Polianka.Root.Obligations.age_text(ms / 1000)

  @doc """
  Read rows via `read` (MFA, extra args then `table` -> list), emit resolutions via `emit` (MFA, extra args then
  `type, node, payload`). Returns `{resolved_count, [%{key, line}]}` for the caller to queue.
  """
  def run(%{read: read, emit: emit} = o, seen) do
    plan = plan(call(read, ["proposals"]), call(read, ["asks"]), o[:now] || System.os_time(:millisecond), seen)

    Enum.reduce(plan, {0, []}, fn
      {:resolve, p, payload}, {n, ls} -> call(emit, ["session.proposal_resolved", p["node"], payload]); {n + 1, ls}
      {:resurface, _p, key, line}, {n, ls} -> {n, ls ++ [%{"key" => key, "line" => line}]}
    end)
  end

  defp call({m, f, a}, args), do: apply(m, f, a ++ args)
end
