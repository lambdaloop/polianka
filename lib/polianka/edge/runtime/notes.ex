defmodule Polianka.Edge.Runtime.Notes do
  @moduledoc false
  # Moved verbatim from Runtime (step 03): the checks below are disabled for the moved code, split planned in step 16.
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  import Polianka.Edge.Runtime.Mirror, only: [row: 2, rows: 1]
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Answers, Roots}
  @live ~w(starting live)
  # R9 (TS root.ts sessionDeltaToRoot / onLedgerChange): hidden next-turn notes. They are kept on
  # the session ("notes") and prepended to its next prompt; no turn is triggered by them.
  # TS inbox.ts: at most 40 entries of 8000 chars (the oldest go first), handed over as a passive
  # message (no turn) at the earliest idle moment: idle now, or when the running turn settles.
  @note_max 40
  @note_chars 8000

  @doc false
  def add_note(st, sid, kind, text) do
    case row(st, sid) do
      nil ->
        st

      s ->
        text = if String.length(text) > @note_chars, do: String.slice(text, 0, @note_chars - 1) <> "…", else: text
        # appended inside the table process: a requeue that lands between a read here and the write is not overwritten
        note = %{"kind" => kind, "text" => text}
        st = Runtime.update(st, sid, fn row -> %{"notes" => Enum.take((row["notes"] || []) ++ [note], -@note_max)} end)
        if s["in_turn"] == true, do: st, else: drain_notes(st, sid)
    end
  end

  # hand the queued notes over passively when the session is live; kept otherwise
  @doc false
  def drain_notes(st, sid) do
    case row(st, sid) do
      %{"notes" => [_ | _] = notes} ->
        if Roots.live?(st, sid) do
          m = Runtime.mod(st)
          text = notes_prefix(notes)
          # cleared first: a send that fails fast requeues from its task, and a clear made after the task started
          # would wipe what it put back
          st = Runtime.update(st, sid, %{"notes" => []})

          Runtime.run(st, fn ->
            requeue_unless_sent(st, sid, notes, Answers.catch_exit(fn -> Runtime.custom_send(m, sid, text, false) end))
          end)

          st
        else
          st
        end

      _ ->
        st
    end
  end

  # The notes are cleared before the send runs (off the runtime process): when the send then fails or its session is
  # gone, they go back in front of whatever was queued meanwhile, instead of being lost.
  @doc false
  def requeue_unless_sent(st, sid, notes, result) do
    if failed?(result) do
      Runtime.update(st, sid, fn row ->
        %{"notes" => Enum.take(notes ++ (row["notes"] || []), -@note_max)}
      end)
    end

    result
  end

  defp failed?({:error, _}), do: true
  defp failed?(:error), do: true
  defp failed?({:exit, _}), do: true
  defp failed?(_), do: false

  @doc false
  def session_delta(st, s, text) do
    me = s["id"]

    case Roots.topic_root(st, s["topic"]) do
      %{"id" => rid} when rid != me -> add_note(st, rid, "polianka.session_delta", text)
      _ -> st
    end
  end

  @doc false
  def ledger_delta(st, topic, author, payload) do
    line =
      case payload do
        %{"kind" => "entry", "entry" => e} ->
          "+ #{e["type"]} [#{e["id"]}] #{String.slice(to_string(e["text"]), 0, 300)}"

        %{"kind" => "status", "status" => %{"target" => t} = x} ->
          "- [#{t}] no longer applies (#{x["op"]})"

        _ ->
          nil
      end

    if line do
      text = "[polianka] Ledger update (binding like your ledger card):\n" <> line

      for {id, s} <- rows(st), s["topic"] == topic, id != author, s["status"] in @live, reduce: st do
        st -> add_note(st, id, "polianka.ledger_delta", text)
      end
    else
      st
    end
  end

  @doc false
  def notes_prefix(notes), do: notes |> Enum.map(& &1["text"]) |> Polianka.Notice.join()

  @doc false
  def with_notes(st, sid, %{"message" => msg} = r)
      when is_binary(msg) and (not is_map_key(r, "type") or :erlang.map_get("type", r) in [nil, "prompt", "follow_up"]) do
    case row(st, sid) do
      %{"notes" => [_ | _] = notes} ->
        {Map.put(r, "message", notes_prefix(notes) <> "\n\n" <> msg), Runtime.update(st, sid, %{"notes" => []})}

      _ ->
        {r, st}
    end
  end

  def with_notes(st, _sid, r), do: {r, st}

  # --- ETS mirror: what the caller-side fast lane reads. Written only by this process (put/2, mirror_base/1,
  # the view task, the {:dyn_sent, sid} dedupe); read by any caller.
end
