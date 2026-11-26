defmodule Polianka.Tools.HumanInput do
  @moduledoc """
  X12 (TS host/jcode-map.ts HumanInputTracker): telling Lili's TUI-typed prompts from the host's own
  sends in a jcode session history. Rows are compared in `norm/1` form (context-ref tags and
  `<system-reminder>` blocks stripped, the `[ISO] ` prefix dropped, whitespace collapsed); a row that
  contains one of the host's noted sends is the host's (jcode may wrap what it was sent), never hers.
  """

  @keep 50

  @doc "The comparable form of a user row."
  def norm(text) do
    text
    |> to_string()
    |> Polianka.ContextRef.strip()
    |> String.replace(~r/<system-reminder>.*?<\/system-reminder>/s, " ")
    |> String.replace(~r/^\s*\[\d{4}-\d\d-\d\dT[^\]]*\]\s*/, "")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  @doc "Note a message the host is about to send (first 200 chars of its norm form; the last 50 kept)."
  def note_send(sent, text) do
    case norm(text) |> String.slice(0, 200) do
      "" -> sent
      n -> Enum.take(sent ++ [n], -@keep)
    end
  end

  @doc "`{:own, sent}` (the noted send consumed) when the row is the host's, else `{:human, norm_text}`."
  def classify(sent, row) do
    n = norm(row)

    case Enum.find_index(sent, &String.contains?(n, &1)) do
      nil -> {:human, n}
      i -> {:own, List.delete_at(sent, i)}
    end
  end
end
