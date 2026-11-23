defmodule Polianka.Notice do
  @moduledoc """
  The one classifier for hub/harness notices that reach a jcode session as user-role text.

  jcode's `send_message` has a `system_reminder` field, but jcode wraps it as a hidden
  `<system-reminder>` block that the model treats as background context, not as a message to act on.
  Hub notices must start turns and be acted on, so they stay plain text with a leading tag
  (`[polianka]`, `[polianka action]`, `[polianka.mode]`, `[polianka watch guard]`,
  `[re: …] [polianka]`, `[from x]`, ...). The server (`Session.Server.harness_row?/1`) and the chat UI
  (`PoliankaWeb.SessionLive.Notes`) both classify with this module so they never disagree.

  `compact/1` is applied when the hub sends a notice: it drops blank lines inside the notice so one
  notice is one paragraph, and the UI can split a jcode batch (paragraphs joined by blank lines)
  into notices and Lili's text without guessing where a notice body ends.
  """

  @ts ~r/^\[\d{4}-\d\d-\d\d[^\]]*\]\s*/

  # [re: …] prefix, then [polianka], [polianka sub words] or [polianka.dotted_type], optionally doubled
  @tag ~r/^(?:\[re:[^\]\n]{0,200}\]\s*)?\[polianka(?:[ .]([a-z_. -]{1,40}))?\](?:\s*\[polianka(?:[ .][a-z_. -]{1,40})?\])?\s*/

  @start ~r/^(?:[✔↺] \S+ (?:complete|reopened)\b|\[(?:re:[^\]\n]*\]\s*\[)?polianka[^\]\n]*\]|\[from [^\]\n]+\]|Agent \S+ finished their work|🐝 \*\*Swarm await|\*\*Background task\*\*|\[Background Task|(?:DM|Broadcast|Message) from \S+|<system-reminder>|\[lane updated by coordinator\]|Resume your task\.|You have \d+ incomplete todos?\.|trace: )/u

  @doc "Drop a leading `[ISO timestamp] ` prefix (jcode todo nudges and queued rows carry one)."
  def strip_ts(text), do: Regex.replace(@ts, String.trim(to_string(text || "")), "")

  @doc "True when the (timestamp-stripped) text starts with a hub/harness notice."
  def start?(text), do: Regex.match?(@start, strip_ts(text))

  @doc """
  The polianka tag of a notice: `{sub, body}` where `sub` is the normalized subtype
  (`"polianka"`, `"action"`, `"watch guard"`, `"mode"`, ...), or nil when the text has no polianka tag.
  """
  def tag(text) do
    t = strip_ts(text)

    case Regex.run(@tag, t) do
      nil ->
        nil

      [whole | sub] ->
        s = case sub do
          [x] -> x |> String.trim() |> String.replace_prefix("polianka.", "")
          _ -> ""
        end

        {if(s == "", do: "polianka", else: s), String.replace_prefix(t, whole, "")}
    end
  end

  @doc "One notice as one paragraph: blank lines inside it collapse to single newlines."
  def compact(text), do: text |> to_string() |> String.trim() |> String.replace(~r/\n[ \t]*(?:\n[ \t]*)+/u, "\n")

  @doc "Several notices joined as jcode batches them (one paragraph each)."
  def join(texts), do: texts |> Enum.map(&compact/1) |> Enum.join("\n\n")
end
