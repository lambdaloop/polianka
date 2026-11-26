defmodule Polianka.Edge.Handoff do
  @moduledoc """
  C51 (TS runtime/handoff.ts): the per-session handoff state machine, pure.

  States: `idle` → `offered` (hub_handoff note outside a flow) | `deferred` (after_task) →
  `preparing` (the session is asked for a note; at most 2 settles, then a fallback note) →
  `switching` (note written) → done: the edge clears the jcode conversation and delivers the
  kickoff, emitting `session.handoff`.

  Every transition returns `{h, actions}`; actions are `{:prep, text}`, `{:switch, note, quality}`
  and `{:resolved, outcome}` for the runtime to carry out. `h` lives on the session record
  under `"handoff"`.

  Gaps vs TS: no away/autonomy auto-approval, no ask card for the offer, no preconditions
  (intents/claims/spec reviews), the fallback note carries no transcript excerpts.
  """

  @headings ["## Takeaway", "## State", "## Next steps", "## Open loops"]

  def blank(k \\ 0),
    do: %{"state" => "idle", "k" => k, "trigger" => nil, "approved" => nil, "note" => nil, "prep_turns" => 0}

  def get(s) when is_map(s), do: Map.merge(blank(), s["handoff"] || %{})

  @doc "Lili's choice (web op handoff): now | after_task | never."
  def decide(h, "never"), do: {Map.merge(blank(h["k"]), %{"suppressed" => true}), [{:resolved, "rejected"}]}

  def decide(h, "after_task"),
    do: {%{h | "state" => "deferred", "trigger" => h["trigger"] || "manual", "approved" => "human"}, []}

  def decide(h, _now), do: prep(%{h | "trigger" => h["trigger"] || "manual", "approved" => "human"})

  @doc "hub_handoff({note}): preparing → switching; outside a flow the note is kept and the flow is offered."
  def note(%{"state" => "preparing"} = h, note),
    do: {%{h | "state" => "switching", "note" => note}, [{:switch, note, "agent"}]}

  def note(%{"state" => "idle"} = h, note), do: {%{h | "state" => "offered", "trigger" => "agent", "note" => note}, []}
  def note(h, note), do: {%{h | "note" => note}, []}

  @doc "The session's turn settled."
  def settled(%{"state" => "deferred"} = h), do: prep(h)

  def settled(%{"state" => "preparing"} = h) do
    n = (h["prep_turns"] || 0) + 1

    if n >= 2,
      do: {%{h | "state" => "switching", "prep_turns" => n}, [{:switch, fallback_note(), "fallback"}]},
      else: {%{h | "prep_turns" => n}, []}
  end

  def settled(h), do: {h, []}

  @doc "The switch went through: back to idle with k + 1."
  def finished(h),
    do: blank((h["k"] || 0) + 1) |> Map.put("last_handoff_at", DateTime.utc_now() |> DateTime.to_iso8601())

  def failed(h), do: blank(h["k"] || 0)

  def valid_note?(note), do: missing(note) == []

  def missing(note) do
    Enum.reject(@headings, fn x ->
      Regex.match?(Regex.compile!("^" <> String.replace(x, " ", "\\s+") <> "\\b", "mi"), to_string(note))
    end)
  end

  defp prep(%{"note" => n} = h) when is_binary(n) and n != "",
    do: {%{h | "state" => "switching"}, [{:switch, n, "agent"}]}

  defp prep(h), do: {%{h | "state" => "preparing", "prep_turns" => 0}, [{:prep, prep_text()}]}

  def prep_text do
    Enum.join(
      [
        "[polianka] Handoff: this session will continue in a fresh context. Before that:",
        "1. Append to the ledger anything a successor must know that is not there yet: agreements with Lili,",
        "   verified facts, dead ends (with reasons), glossary terms. One ledger_append per item.",
        "2. Call hub_handoff({note}) with markdown using exactly these headings:",
        "   ## Takeaway (one line) / ## Goal / ## State (Done, In progress, Blocked) / ## Next steps (numbered) /",
        "   ## Open loops (watches, asks, intents, children, worktree, build gate, write roots, cluster runs) /",
        "   ## Key files / ## Not yet in the ledger (ideally empty)",
        "   Keep it under 800 words. Reference ledger ids instead of restating entries.",
        "3. Then end your turn. Do not start new work."
      ],
      "\n"
    )
  end

  def fallback_note do
    Enum.join(
      [
        "## Takeaway",
        "(the session did not write a handoff note)",
        "",
        "## State",
        "- (fallback note; the session did not write one)",
        "",
        "## Next steps",
        "1. Re-read your report, the ledger card and open loops; continue the task.",
        "",
        "## Open loops",
        "- see the hub"
      ],
      "\n"
    )
  end

  def kickoff(name, sid, k, note) do
    next =
      note
      |> String.split(~r/^## Next steps\s*$/m)
      |> Enum.at(1, "")
      |> String.split(~r/^## /m)
      |> hd()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.find("the first of your next steps", &Regex.match?(~r/^\d+\./, &1))

    Enum.join(
      [
        "[polianka] You are continuing session \"#{name}\" (#{sid}) in a fresh context after handoff ##{k}.",
        "Below: the handoff note from your previous context. Trust the ledger over the note if they disagree.",
        "",
        String.trim(note),
        "",
        "Read back first: restate your report's Now and your open loops in one or two lines in your first message, then continue.",
        "Start with: #{next}"
      ],
      "\n"
    )
  end
end
