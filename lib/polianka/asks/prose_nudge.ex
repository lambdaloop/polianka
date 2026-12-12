defmodule Polianka.Asks.ProseNudge do
  @moduledoc """
  A turn that ends on a question for Lili written in prose ("held until Lili answers ...") with no card
  open: Lili cannot find or answer it. `text/3` gives the one-line nudge the root sends the session, so it
  files the question with `hub_ask` (non-blocking mid-work). Pure.
  """

  @waiting ~r/\b(until|till|once|when)\s+(lili|you)\s+(answers?|decides?|confirms?|replies|picks?|approves?|chooses?)\b|\bwait(?:s|ing)?\s+(on|for)\s+(lili\b|your\s+(answer|decision|reply|call|go[- ]ahead))|\bheld\s+until\b[^.\n]{0,100}\b(answers?|decides?|decision|confirms?)\b|\blili'?s\s+(answer|decision|call|go[- ]ahead)\b|\bneeds?\s+(lili'?s?|your)\s+(answer|decision|input|call)\b/iu

  @text "You ended on a question for Lili in prose and no card is open. File it with hub_ask " <>
          "(blocking false, recommended, meanwhile) so she can answer it."

  @doc "True when the text ends a turn waiting on Lili's answer in prose."
  @spec prose?(term()) :: boolean()
  def prose?(last) when is_binary(last), do: Regex.match?(@waiting, last)
  def prose?(_), do: false

  @doc "The nudge for a turn's last text, or nil (no prose question, or the session already has an open ask)."
  @spec text(term(), term(), term()) :: String.t() | nil
  def text(last, asks, sid) when is_binary(sid) do
    if prose?(last) and not open_ask?(asks, sid), do: @text
  end

  def text(_, _, _), do: nil

  defp open_ask?(asks, sid) when is_list(asks) do
    Enum.any?(asks, &(is_map(&1) and (&1["session"] || &1["node"]) == sid and &1["status"] in [nil, "open"]))
  end

  defp open_ask?(_, _), do: false
end
