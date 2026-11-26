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

  @start ~r/^(?:[✔↺] \S+ (?:complete|reopened)\b|\[(?:re:[^\]\n]*\]\s*\[)?polianka[^\]\n]*\]|\[from [^\]\n]+\]|Agent \S+ finished their work|🐝 \*\*Swarm await|\*\*Background task\*\*|\[Background Task|(?:DM|Broadcast|Message) from \S+|<system-reminder>|\[lane updated by coordinator\]|Resume your task\.|Also, for information \(no action unless|You have \d+ incomplete todos?\.|hub_run_approved \S+: |trace: )/u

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
        s =
          case sub do
            [x] -> x |> String.trim() |> String.replace_prefix("polianka.", "")
            _ -> ""
          end

        {if(s == "", do: "polianka", else: s), String.replace_prefix(t, whole, "")}
    end
  end

  # notices whose body may run over several paragraphs: hub/agent messages and reports, and jcode's
  # own swarm/background notices ("Agent X finished…\n\nLane plan:…\n\nFinal response:…",
  # "🐝 **Swarm await finished**\n\nAwait satisfied…", "**Background task** `id` · …\n\n…")
  @body ~r/^(?:\[polianka\] (?:message|report) from |\[from |(?:DM|Broadcast|Message) from |Agent \S+ finished their work|🐝 \*\*Swarm await|\*\*Background task\*\*|\[Background Task)/u

  @doc """
  The typed `display` field sent beside a notice's text: `%{kind: "notice", summary: line, source: "polianka"}`,
  or nil when the text is not a Polianka-tagged notice. The text keeps its `[polianka]` prefix (the model and
  older jcode read it); the summary is the first line of the body, at most 120 chars.
  """
  def display(text) do
    case tag(text) do
      {_sub, body} ->
        line = body |> String.split("\n", parts: 2) |> hd() |> String.trim()
        line = if String.length(line) > 120, do: String.slice(line, 0, 119) <> "…", else: line
        %{kind: "notice", summary: line, source: "polianka"}

      nil ->
        nil
    end
  end

  @doc "True when the notice's body may span the following paragraphs."
  def body?(text), do: Regex.match?(@body, strip_ts(text))

  @doc """
  Split a user-role text (a jcode batch: paragraphs joined by blank lines) into segments. A
  paragraph that doesn't start a notice belongs to the notice before it when that notice carries a
  body (`body?/1`) or when another notice follows (it sits inside a run of notices, so it can't be
  Lili's prompt, which comes last).
  """
  def segments(text) do
    paras = text |> to_string() |> String.split(~r/\n\s*\n/u) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    starts = Enum.map(paras, &start?/1)

    later =
      starts |> Enum.reverse() |> Enum.scan(false, &(&1 or &2)) |> Enum.reverse() |> tl_or_empty() |> Kernel.++([false])

    paras
    |> Enum.zip(Enum.zip(starts, later))
    |> Enum.reduce([], fn {p, {start, notice_after}}, acc ->
      cond do
        acc == [] or start ->
          acc ++ [p]

        start?(List.last(acc)) and (notice_after or body?(List.last(acc))) ->
          List.update_at(acc, -1, &(&1 <> "\n\n" <> p))

        true ->
          acc ++ [p]
      end
    end)
  end

  defp tl_or_empty([]), do: []
  defp tl_or_empty([_ | t]), do: t

  @doc "The human part of a user-role text: its non-notice segments joined, `\"\"` when it is all notices."
  def human(text), do: text |> segments() |> Enum.reject(&start?/1) |> Enum.join("\n\n")

  @doc "True when the whole text is notices (no human segment)."
  def notice?(text), do: human(text) == ""

  @doc "One notice as one paragraph: blank lines inside it collapse to single newlines."
  def compact(text), do: text |> to_string() |> String.trim() |> String.replace(~r/\n[ \t]*(?:\n[ \t]*)+/u, "\n")

  @doc "Several notices joined as jcode batches them (one paragraph each)."
  def join(texts), do: texts |> Enum.map(&compact/1) |> Enum.join("\n\n")
end
