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
  Decisions for open proposals. Returns
  `[{:resolve, proposal, payload} | {:reopen, proposal, old_ask} | {:resurface, proposal, key, line}]`.
  `seen` = keys already re-surfaced (`MapSet` or list); they are not repeated.
  """
  def plan(proposals, asks, now, seen \\ []) do
    asks = Map.new(asks || [], &{&1["id"], &1})
    seen = MapSet.new(seen)

    for p <- proposals || [],
        p["state"] == "open",
        start_card?(p),
        d <- decide(p, asks[p["ask"]], now),
        not seen?(d, seen),
        do: d
  end

  # Only session proposals carry a Start card in Needs you. Build suggestions, skills, rules etc. are fyi
  # rows on their own pages: nudging the manager about them points Lili at a card she cannot see.
  defp start_card?(p), do: p["kind"] in [nil, "session"]

  defp seen?({:resurface, _, key, _}, seen), do: MapSet.member?(seen, key)
  defp seen?({:reopen, p, _}, seen), do: MapSet.member?(seen, "proposal:#{p["id"]}:start")
  defp seen?(_, _), do: false

  defp decide(p, ask, now) do
    age = fn at -> now - (Text.parse_iso_ms(at) || now) end
    name = p["name"] || p["id"]

    cond do
      ask != nil and ask["status"] in ["cancelled", "expired", "superseded"] ->
        [
          {:resolve, p,
           %{
             "proposal" => p["id"],
             "outcome" => "cancelled",
             "by" => "system",
             "via" => "start card #{ask["status"]}",
             "ask" => ask["id"],
             "name" => p["name"],
             "version" => p["version"]
           }}
        ]

      ask != nil and ask["status"] in ["answered", "closed"] and
          age.(ask["closed_at"] || ask["created_at"]) > @start_stuck_ms ->
        # TS proposals.ts start(): nothing was started, so the proposal keeps a fresh Start card
        # (the old one is used up) and the manager hears about it once
        [
          {:reopen, p, ask},
          {:resurface, p, "proposal:#{p["id"]}:start",
           "Proposal #{name} is stuck: its Start card was answered #{ago(age.(ask["closed_at"] || ask["created_at"]))} ago but no session started. A fresh Start card is open for Lili; re-propose it or cancel it if it is no longer wanted."}
        ]

      age.(p["created_at"]) > @open_stuck_ms ->
        [
          {:resurface, p, "proposal:#{p["id"]}:open",
           "Proposal #{name} has been open #{ago(age.(p["created_at"]))} without a decision."}
        ]

      true ->
        []
    end
  end

  defp ago(ms), do: Polianka.Root.Obligations.age_text(ms / 1000)

  @doc """
  Read rows via `read` (MFA, extra args then `table` -> list), emit resolutions via `emit` (MFA, extra args then
  `type, node, payload`). Returns `{resolved_count, [%{key, line}]}` for the caller to queue.
  An optional `catch_up` (MFA, no extra args) runs first, so asks another writer appended to the store are read.
  """
  def run(%{read: read} = o, seen) do
    catch_up(o)
    asks = call(read, ["asks"])
    plan = plan(call(read, ["proposals"]), asks, o[:now] || System.os_time(:millisecond), seen)
    have = MapSet.new(asks || [], & &1["id"])

    apply_plan(plan, o, have, {0, Polianka.Root.ApprovalWatch.run(o, seen, asks)})
  end

  defp catch_up(%{catch_up: f}) do
    call(f, [])
    :ok
  end

  defp catch_up(_), do: :ok

  defp apply_plan(plan, %{emit: emit} = o, have, acc) do
    Enum.reduce(plan, acc, fn
      {:resolve, p, payload}, {n, ls} ->
        call(emit, ["session.proposal_resolved", p["node"], payload])
        {n + 1, ls}

      {:reopen, p, ask}, {n, ls} ->
        reopen(o, p, ask, have)
        {n, ls}

      {:resurface, _p, key, line}, {n, ls} ->
        {n, ls ++ [%{"key" => key, "line" => line}]}
    end)
  end

  @doc """
  A fresh open Start card copied from the used-up one, linked to the proposal's current version.
  Returns `{ask_payload, revised_payload}` (pure, for tests).
  """
  def reopen_events(p, ask, new_id, now_iso) do
    keep = ~w(node session kind takeaway body evidence options recommended allow_free_text blocking
              irreversible_class meanwhile access questions unblocks reversible files risk)

    card =
      ask
      |> Map.take(keep)
      |> Enum.reject(fn {_, v} -> v == nil end)
      |> Map.new()
      |> Map.merge(%{
        "id" => new_id,
        "status" => "open",
        "created_at" => now_iso,
        "reopened_from" => ask["id"],
        "proposal" => p["id"]
      })

    rev = %{
      "proposal" => p["id"],
      "version" => p["version"],
      "sha" => p["current_sha"],
      "parent" => p["node"],
      "name" => p["name"],
      "ask" => new_id,
      "body" => p["body"] || %{},
      "changed" => [],
      "reopened" => true
    }

    {card, rev}
  end

  @doc """
  The reopened card's id, derived from (proposal id, old ask id): a crash between the two emits
  re-derives the same id on the next sweep, so `ask.created` lands on the same card (idempotent by
  id) and only one Start card is ever open (robustness audit section 6).
  """
  def reopen_id(p, ask) do
    h =
      :crypto.hash(:sha256, "#{p["id"]}\0#{ask["id"]}")
      |> Base.encode32(case: :lower, padding: false)
      |> binary_part(0, 26)

    "a_r" <> h
  end

  defp reopen(o, p, ask, have) do
    now = o[:now] || System.os_time(:millisecond)
    iso = now |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    id = reopen_id(p, ask)
    {card, rev} = reopen_events(p, ask, id, iso)
    # a previous sweep crashed after creating the card: only the revision is still missing
    unless MapSet.member?(have, id), do: call(o.emit, ["ask.created", p["node"], card])
    call(o.emit, ["session.proposal_revised", p["node"], rev])
  end

  defp call({m, f, a}, args), do: apply(m, f, a ++ args)
end
