defmodule Polianka.Root.ApprovalWatch do
  @moduledoc """
  A card routed to the manager waits for the manager. It never expires, is never answered by a timer
  and never moves to Lili. What the watch does instead, from the root's sweep:

    * the manager is reminded once per interval: first after `approval_remind_first_s`, then every
      `approval_remind_every_s`, until the card is answered;
    * the asking session shows "waiting on manager" while its own card is pending;
    * a card pending past `approval_session_note_s` tells its session it is still waiting and reminds the
      manager once more.

  `plan/4` is pure over the `asks` rows; `run/3` reads the rows, emits the status marker and sends the
  session note, and returns the manager lines for the caller to queue (once per key via `seen`).
  """
  alias Polianka.Root.{Obligations, Text}

  @marker "waiting on manager"

  def marker, do: @marker

  @doc "The intervals in seconds, from config."
  def config do
    %{
      first: Polianka.Config.get(:approval_remind_first_s),
      every: Polianka.Config.get(:approval_remind_every_s),
      note: Polianka.Config.get(:approval_session_note_s)
    }
  end

  @doc "Open cards the manager must decide: routed to it, not answered."
  def pending(asks) do
    for a <- asks || [], a["status"] in [nil, "open"], routed?(a), is_binary(session(a)), do: a
  end

  defp routed?(a), do: a["route"] == "manager" or get_in(a, ["access", "route"]) == "manager"
  defp session(a), do: a["session"] || a["node"]

  @doc """
  Effects for one sweep: `%{lines: [%{"key", "line"}], notes: [{sid, text}], status: [{sid, detail | nil}]}`.
  `sessions` are the session rows (to find the status marker to set or clear), `seen` the keys already queued.
  """
  def plan(asks, sessions, now_ms, seen, cfg \\ nil) do
    cfg = cfg || config()
    seen = MapSet.new(seen)
    cards = pending(asks)
    per = Enum.map(cards, &card_effects(&1, age_s(&1, now_ms), seen, cfg))

    %{
      lines: Enum.flat_map(per, & &1.lines),
      notes: Enum.flat_map(per, & &1.notes),
      status: status(cards, sessions)
    }
  end

  defp card_effects(a, age, seen, cfg) do
    n = slot(age, cfg)

    keys = [
      {"approval:#{a["id"]}:#{n}", n > 0, manager_line(a, age)},
      {"approval:#{a["id"]}:session", age >= cfg.note, session_line(a, age)}
    ]

    fresh = for {key, due, line} <- keys, due, not MapSet.member?(seen, key), do: %{"key" => key, "line" => line}
    noted = Enum.any?(fresh, &String.ends_with?(&1["key"], ":session"))
    %{lines: fresh, notes: if(noted, do: [{session(a), session_text(a, age)}], else: [])}
  end

  defp age_s(a, now_ms) do
    case Text.parse_iso_ms(a["created_at"]) do
      ms when is_integer(ms) -> max(0, div(now_ms - ms, 1000))
      _ -> 0
    end
  end

  # slot 0 until the first interval, then one slot per further interval: only the current slot is raised
  defp slot(age, cfg) when age < cfg.first, do: 0
  defp slot(age, cfg), do: 1 + div(age - cfg.first, max(cfg.every, 1))

  defp session_text(a, age),
    do:
      "Your request #{a["id"]} is still waiting on the manager (#{Obligations.age_text(age)}). Nothing was decided: keep working on what does not need it."

  defp session_line(a, age),
    do:
      "Approval card #{a["id"]} from #{session(a)} is still waiting on you after #{Obligations.age_text(age)}; its session was told. Decide it with hub_approve (once or deny)."

  defp manager_line(a, age) do
    what = a["takeaway"] || a["title"] || a["id"]

    "Approval card #{a["id"]} from #{session(a)} has waited #{Obligations.age_text(age)} for your decision: #{String.slice(to_string(what), 0, 140)}. " <>
      "Decide it now with hub_approve (once or deny). It stays with you: it is never sent to Lili and does not expire."
  end

  defp status(cards, sessions) do
    waiting = MapSet.new(cards, &session/1)

    for s <- sessions || [], is_binary(s["id"]), s["status"] not in ["complete", "done"], reduce: [] do
      acc ->
        cond do
          MapSet.member?(waiting, s["id"]) and s["status_detail"] != @marker -> [{s["id"], @marker} | acc]
          not MapSet.member?(waiting, s["id"]) and s["status_detail"] == @marker -> [{s["id"], nil} | acc]
          true -> acc
        end
    end
  end

  @doc """
  The sweep step: `o` is the proposals option (`read`, `emit` MFAs, optional `:now`, `:note` (fn sid, text),
  optional `:cfg`). Returns the manager lines `[%{"key", "line"}]`.
  """
  def run(%{read: read, emit: emit} = o, seen, asks) do
    now = o[:now] || System.os_time(:millisecond)
    sessions = call(read, ["sessions"])
    p = plan(asks, sessions, now, seen, o[:cfg])

    for {sid, detail} <- p.status, do: call(emit, ["session.status", sid, %{"status_detail" => detail}])
    if note = o[:note], do: for({sid, text} <- p.notes, do: note.(sid, text))
    p.lines
  end

  defp call({m, f, a}, args), do: apply(m, f, a ++ args)
end
