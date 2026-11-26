defmodule PoliankaWeb.SessionLive.Notes do
  @moduledoc """
  Port of the Python hub's `web/notes.py` (note_view) and the summary-row key of `web/livemd.py`
  (tool_view): how non-assistant transcript entries and tool calls read in the chat.
  """

  alias Polianka.Notice
  alias PoliankaWeb.SessionLive.ToolSummary

  @label %{
    "msg" => "Message",
    "resume" => "Resumed",
    "wake" => "Watch",
    "watch_nudge" => "Watch",
    "recovery" => "Recovery",
    "ledger_delta" => "Ledger update",
    "ledger_refresh" => "Ledger",
    "access" => "Access",
    "intent_note" => "Intent",
    "ask_answer" => "Answer",
    "untriaged" => "Ideas",
    "cycle" => "Explore",
    "mode" => "Mode",
    "handoff" => "Handoff"
  }

  @minor %{
    "ledger_delta" => {"ledger", "≡", "ledger"},
    "ledger_refresh" => {"ledger", "≡", "ledger"},
    "wake" => {"watch", "⧗", "watch"},
    "watch_nudge" => {"watch", "⧗", "watch"},
    "intent_note" => {"intent", "·", "intent"},
    "obligations" => {"wait", "⧗", "waiting"},
    "recovery" => {"recovery", "⟲", "recovery"},
    "action" => {"action", "⚙", "action"},
    "access" => {"access", "⚙", "access"},
    "resume" => {"resume", "⟲", "resumed"},
    "session_delta" => {"delta", "Δ", "session"},
    "review_feedback" => {"feedback", "·", "feedback"},
    "build_gate" => {"gate", "⚙", "build gate"},
    "sibling" => {"delta", "Δ", "session"},
    "edit_note" => {"action", "✎", "edit"},
    "skill_nudge" => {"intent", "·", "skill"},
    "pi-rlm-runtime.message" => {"sub", "·", "sub-agent"}
  }

  @doc "→ %{kind: ctx | note | cmd | minor | trace | hidden, ...}"
  def view(kind, ct, text) do
    ct = ct || ""
    text = to_string(text || "")
    short = String.replace(ct, "polianka.", "")
    tv = if ct == "polianka.trace", do: trace_view(text)

    cond do
      kind == "compaction" or
        (kind == "system" and String.length(text) > 280 and
           not String.starts_with?(text, ["$ ", "retry · ", "error: "])) or
          Enum.any?(~w(handoff kickoff summary task_card), &String.contains?(short, &1)) ->
        ctx_view(kind, short, text)

      kind == "system" and String.starts_with?(text, "$ ") ->
        cmd_view(text)

      kind == "system" ->
        system_view(text)

      tv != nil ->
        tv

      true ->
        note_view(ct, short, Regex.replace(~r/^\[polianka[^\]]*\]\s*/, text, "", global: false))
    end
  end

  defp ctx_view(kind, short, text) do
    label =
      if kind in ["compaction", "system"],
        do: "Context summary",
        else: @label[short] || cap(short) || "Note"

    %{
      kind: :ctx,
      label: label,
      text: text,
      preview: preview(text),
      chars: String.length(text),
      sub:
        cond do
          kind == "compaction" -> "context compacted"
          kind == "system" -> "summary"
          true -> ""
        end
    }
  end

  defp cmd_view(text) do
    {cmd, out} =
      case String.split(text, "\n", parts: 2) do
        [c, o] -> {c, o}
        [c] -> {c, ""}
      end

    %{kind: :cmd, label: String.slice(cmd, 2..-1//1), text: out}
  end

  defp system_view(text) do
    cond do
      m = Regex.run(~r/^retry · ([^:]+): (.*)$/s, text) ->
        [_, label, raw] = m
        label = String.trim(label)

        summ =
          case Regex.run(~r/^(\d{3})\b/, raw) do
            [_, code] -> "#{label} (#{code})"
            _ -> label
          end

        minor("retry", "↻", "retried", summ, raw) |> Map.merge(%{exp: true, raw: true})

      m = Regex.run(~r/^error: (.*)$/s, text) ->
        [_, raw] = m
        minor("error", "⚠", "error", err_short(raw), raw) |> Map.merge(%{exp: true, raw: true, err: true})

      true ->
        minor("note", "·", "note", preview(text, 1, 160), text)
    end
  end

  defp note_view(ct, short, body) do
    cond do
      String.starts_with?(ct, "polianka.") and redundant(short, body) ->
        %{kind: :hidden}

      ct == "polianka.lili_note" ->
        said =
          case Regex.run(~r/^Lili said to the manager, naming you: "(.*)"\s*$/s, body) do
            [_, t] -> t
            _ -> body
          end

        %{kind: :trace, who: "manager", text: said, ref: "", said: true}

      m = Regex.run(~r/^\[from ([^\]\n]{1,80})\]\s*/, body) ->
        [whole, from] = m
        rest = String.replace_prefix(body, whole, "")
        # a relay of Lili's own words stays open; other agent-to-agent messages fold to one line
        if Regex.match?(~r/^Lili\b/, rest),
          do: Map.put(note("Message from #{from}", rest), :lili, true),
          else: msg(from, rest)

      m = short == "msg" && Regex.run(~r/^message from ([^\s(:]{1,80})[^\n:]*:\s*/, body) ->
        [whole, from] = m
        msg(from, String.replace_prefix(body, whole, ""))

      short in ["msg", "ask_answer"] ->
        note(@label[short], body)

      true ->
        minor_view(ct, short, body)
    end
  end

  defp minor_view(ct, short, body) do
    {k, icon, lab} =
      @minor[short] || @minor[ct] || {"note", "·", if(short == "", do: "note", else: String.replace(short, "_", " "))}

    body = if ct == "pi-rlm-runtime.message", do: Regex.replace(~r/^Message from [^\n]*:\s*/, body, ""), else: body
    minor(k, icon, lab, minor_summary(short, body), body)
  end

  defp minor_summary(short, body) when short in ["ledger_delta", "ledger_refresh"] do
    ch = body |> String.split("\n") |> Enum.filter(&Regex.match?(~r/^\s*[+\-−~]\s/u, &1))

    first =
      case ch do
        [f | _] -> preview(f |> String.trim_leading() |> String.replace(~r/^[+\-−~ ]+/u, "") |> String.trim(), 1, 110)
        _ -> ""
      end

    head = if short == "ledger_refresh", do: "refreshed after compaction", else: ""
    n = if ch != [], do: "#{length(ch)} change#{if length(ch) != 1, do: "s"}", else: ""

    case Enum.reject([head, n, first], &(&1 == "")) do
      [] -> preview(body, 1, 140)
      xs -> Enum.join(xs, " · ")
    end
  end

  defp minor_summary("recovery", body), do: preview(Regex.replace(~r/^\*\*Recovery — /u, body, "**"), 2, 160)
  defp minor_summary(_short, body), do: preview(body, 1, 160)

  # ---- jcode harness notifications delivered as user-role messages ----

  @human_actors ~w(human lili)

  @doc """
  Provenance of a transcript user row (its body): `:human` when the actor is positively human,
  `:system` when it is known not to be (an agent/system actor, a native row without an actor, or a
  jcode history row without an actor), `:legacy` for old/imported rows with no provenance at all.
  """
  def provenance(body, id \\ nil) do
    actor = body_get(body, "actor")

    cond do
      actor in @human_actors -> :human
      is_binary(actor) and actor != "" -> :system
      body_get(body, "src") == "native" -> :system
      String.contains?(to_string(id || body_get(body, "entry_id") || body_get(body, "id")), ":hist:") -> :system
      true -> :legacy
    end
  end

  defp body_get(m, k) when is_map(m), do: Map.get(m, k) || Map.get(m, String.to_atom(k))
  defp body_get(_, _), do: nil

  @doc """
  `{[note view], bubble_text}` for a user row: only a row proven human (or a legacy row the text
  classifier lets through) keeps a bubble; anything else becomes notes, never a bubble.
  """
  def user_split(text, body, id \\ nil) do
    {notes, rest} = harness_split(text)

    case provenance(body, id) do
      :human -> {notes, rest}
      :system -> if rest == "", do: {notes, ""}, else: {notes ++ [generic(rest)], ""}
      :legacy -> if rest != "" and tagged?(rest), do: {notes ++ [generic(rest)], ""}, else: {notes, rest}
    end
  end

  # a leading "[tag] " (any injected notice: "[foo] bar") is never typed by Lili
  defp tagged?(t), do: Regex.match?(~r/^\[[A-Za-z][\w .:\/-]{0,40}\]\s/u, String.trim(t))

  @doc "Generic system note: first line as the summary, the full text expandable."
  def generic(text) do
    t = String.trim(text)
    first = t |> String.split("\n") |> Enum.find("", &(String.trim(&1) != "")) |> String.trim()
    minor("sys", "◈", "system", preview(first, 1, 160), t) |> Map.put(:exp, t != first)
  end

  @doc """
  Split a user-role message into harness notes and the human remainder:
  `{[minor note view], rest}`. Leading `<system-reminder>` blocks become notes; if the remaining
  text is itself a harness notification (agent finished, swarm await, background task, todo nudge,
  lane update, resume nudge, attached image) it becomes a note too and `rest` is `""`.
  Real Lili text is returned unchanged in `rest` and stays a user bubble.
  """
  def harness_split(text) do
    {rems, rest} = take_reminders(to_string(text || ""), [])
    rest = String.trim(rest)

    # a jcode batch (several paragraphs, at least two segments) is split first so one notice at the
    # top can't swallow the notices and Lili text after it
    case batch_segments(rest) do
      [_, _ | _] ->
        split_batch(rems, rest)

      _ ->
        case harness_view(rest) do
          nil -> {rems, rest}
          hv -> {rems ++ [hv], ""}
        end
    end
  end

  # jcode joins messages queued while the session was busy with blank lines, so one user row can
  # carry several hub notices ("✔ x complete", "[polianka] message from …") and maybe Lili's text.
  # Each notice becomes a note; only the human paragraphs stay a user bubble.
  defp split_batch(rems, rest) do
    segs = batch_segments(rest)

    if length(segs) < 2 do
      {rems, rest}
    else
      {notes, human} =
        Enum.reduce(segs, {[], []}, fn seg, {ns, hs} ->
          case harness_view(seg) do
            nil -> {ns, hs ++ [seg]}
            hv -> {ns ++ [hv], hs}
          end
        end)

      {rems ++ notes, Enum.join(human, "\n\n")}
    end
  end

  @doc false
  # segmentation is the shared classifier's (the server uses the same one)
  def batch_segments(text), do: Notice.segments(text)

  defp take_reminders(text, acc) do
    t = String.trim_leading(text)

    with "<system-reminder>" <> after_open <- t,
         [body, rest] <- String.split(after_open, "</system-reminder>", parts: 2) do
      take_reminders(rest, acc ++ [reminder_view(body)])
    else
      _ -> {acc, text}
    end
  end

  defp reminder_view(body) do
    b = String.trim(body)

    summ =
      cond do
        String.starts_with?(b, "# Session Context") -> "session context"
        String.starts_with?(b, "This is an efficiency nudge") -> "fold context nudge"
        true -> preview(b, 1, 140)
      end

    minor("sysrem", "·", "system reminder", summ, b) |> Map.merge(%{exp: true, raw: true})
  end

  @doc "One harness notification → minor note view, or nil for a real user message."
  def harness_view(text) do
    t = String.trim(to_string(text || ""))
    # todo nudges may carry a leading "[2026-…] " timestamp
    tt = Regex.replace(~r/^\[\d{4}-\d\d-\d\d[^\]]*\]\s*/, t, "")

    if t == "",
      do: nil,
      else: harness_a(t, tt) || harness_b(t, tt) || harness_c(t, tt) || harness_d(t, tt) || harness_e(t, tt)
  end

  defp harness_a(t, tt) do
    cond do
      m = Regex.run(~r/^Agent (\S+) finished their work and is ready for more\./, t) ->
        minor("agent", "✓", "agent", "#{Enum.at(m, 1)} finished#{final_response(t)}", t)

      String.starts_with?(t, "🐝 **Swarm await finished**") ->
        rest = t |> String.replace_prefix("🐝 **Swarm await finished**", "") |> preview(1, 140)
        minor("agent", "🐝", "swarm await finished", rest, t)

      m = Regex.run(~r/^\*\*Background task\*\* `([^`]+)`((?: · [^\n]*)?)/u, t) ->
        [_, id, tail] = m
        background_task(id, tail, t)

      # broker outcomes of hub_run_approved: "hub_run_approved <id>: exit 0 (323 ms)\n<output>"
      m = Regex.run(~r/^hub_run_approved (\S+): ([^\n]*)/u, tt) ->
        [_, id, head] = m
        err = Regex.match?(~r/exit [1-9]|refused|denied|failed|timed out/u, head)

        minor("bg", if(err, do: "✕", else: "⚙"), "approved run", "#{id} · #{ToolSummary.short(head, 140)}", t)
        |> Map.merge(%{exp: true, err: err})

      true ->
        nil
    end
  end

  # " · <last reply>" of a finished agent's notice, or ""
  defp final_response(t) do
    case Regex.run(~r/\nFinal response:\s*\n(.*)/s, t) do
      [_, r] -> " · " <> preview(r, 1, 140)
      _ -> ""
    end
  end

  defp background_task(id, tail, t) do
    parts =
      tail |> String.split(" · ", trim: true) |> Enum.map(&String.trim/1) |> Enum.map(&String.replace(&1, "`", ""))

    err =
      Enum.any?(parts, &Regex.match?(~r/failed|✗|error|cancel/u, &1)) or
        Regex.match?(~r/exit [1-9]/, tail)

    summ = Enum.join([id | parts], " · ")

    minor("bg", if(err, do: "✕", else: "⚙"), "background task", summ, t)
    |> Map.merge(%{exp: true, err: err})
  end

  defp harness_b(t, tt) do
    cond do
      m = Regex.run(~r/^You have (\d+) incomplete todos?\. Continue working, or update the todo tool\./, tt) ->
        items = Regex.scan(~r/^- "(.*)"\s*$/m, tt) |> Enum.map(&Enum.at(&1, 1))
        summ = "#{Enum.at(m, 1)} incomplete" <> if(items != [], do: " · " <> Enum.join(items, ", "), else: "")
        minor("todo", "☐", "todo nudge", ToolSummary.short(summ, 160), t)

      m = Regex.run(~r/^(DM|Broadcast|Message) from ([^\s:]{1,80})(?: in #?[^\s:]{1,80})?:\s*(.*)/su, tt) ->
        [_, kind, who, body] = m
        label = if kind == "Broadcast", do: "broadcast", else: "message"
        minor("agent", "✉", label, "#{who} · " <> preview(body, 1, 160), t) |> Map.merge(%{exp: true})

      true ->
        nil
    end
  end

  defp harness_c(_t, tt) do
    cond do
      # agent-to-agent deliveries (hub_send / contact_parent) reach the session as user rows: fold them
      m = Regex.run(~r/^\[polianka\] message from ([^\s(:]{1,80})[^\n:]*:\s*/, tt) ->
        [whole, from] = m
        msg(from, String.replace_prefix(tt, whole, ""))

      # contact_parent reports: "[polianka] report from X (done):\n..."
      m = Regex.run(~r/^\[polianka\] report from ([^\s(:]{1,80})\s*(?:\(([^)\n]{1,40})\))?:?\s*/, tt) ->
        [whole, from | why] = m
        body = String.replace_prefix(tt, whole, "")

        r =
          case why do
            [w] when w != "" -> "report (#{w})"
            _ -> "report"
          end

        msg(from, body) |> Map.merge(%{k: "report", icon: "⚑", label: "#{from} · #{r}"})

      m = Regex.run(~r/^\[from ([^\]\n]{1,80})\]\s*/, tt) ->
        [whole, from] = m
        msg(from |> String.split([" (", ";"]) |> hd() |> String.trim(), String.replace_prefix(tt, whole, ""))

      true ->
        nil
    end
  end

  defp harness_d(t, tt) do
    cond do
      # every system line the hub injects: [polianka], [polianka action], [polianka answer], [polianka watch] ...
      # every system line the hub injects: [polianka], [polianka action], [polianka watch guard],
      # [polianka.mode], [re: …] [polianka] ... (one classifier, Polianka.Notice)
      tg = Notice.tag(tt) ->
        {sub, body} = tg
        {k, icon, label} = tag_kind(sub)
        minor(k, icon, label, preview(body, 1, 160), t)

      # hub session deltas: "✔ name complete[: outcome]", "↺ name reopened"
      m = not String.contains?(tt, "\n\n") && Regex.run(~r/^([✔↺]) (\S+) (complete|reopened)\b:?\s*(.*)/su, tt) ->
        [_, icon, who, what, rest] = m

        minor(
          "session",
          icon,
          "session",
          "#{who} #{what}" <> if(rest != "", do: " · " <> preview(rest, 1, 140), else: ""),
          t
        )

      String.starts_with?(t, "[lane updated by coordinator]") ->
        minor(
          "todo",
          "☐",
          "lane updated",
          preview(String.replace_prefix(t, "[lane updated by coordinator]", ""), 1, 140),
          t
        )

      true ->
        nil
    end
  end

  defp tag_kind(sub) do
    case sub do
      "action" -> {"action", "⚙", "action"}
      "answer" -> {"answer", "✓", "answer"}
      "watch" <> _ -> {"watch", "⧗", String.replace(sub, "_", " ")}
      "polianka" -> {"note", "◈", "polianka"}
      s -> {"note", "◈", String.replace(s, "_", " ")}
    end
  end

  defp harness_e(t, tt) do
    cond do
      String.starts_with?(t, "Resume your task.") ->
        minor(
          "resume",
          "⟲",
          "resume",
          preview(String.replace_prefix(t, "Resume your task.", ""), 1, 140)
          |> then(&if(&1 == "", do: "nudge", else: &1)),
          t
        )

      m = Regex.run(~r/^\[Attached image associated with the preceding tool result: ([^\]]+)\]$/, t) ->
        minor("action", "▣", "image", ToolSummary.tail(Enum.at(m, 1)), t)

      # anything else the shared classifier calls a notice is folded, never a user bubble
      Notice.start?(tt) ->
        minor("note", "◈", "notice", preview(tt, 1, 160), t)

      true ->
        nil
    end
  end

  defp note(label, body) do
    lines = body |> String.split("\n") |> Enum.reject(&(String.trim(&1) == ""))

    %{
      kind: :note,
      label: label,
      text: body,
      preview: preview(body),
      long: String.length(body) > 360 or length(lines) > 4,
      chars: String.length(body)
    }
  end

  @doc "Agent-to-agent message: one folded line `sender → receiver · first line` (receiver filled in by the page)."
  def msg(from, body) do
    first = body |> String.split("\n") |> Enum.find("", &(String.trim(&1) != "")) |> String.trim()

    %{
      kind: :minor,
      k: "msg",
      icon: "✉",
      label: from,
      from: from,
      summary: preview(first, 1, 120),
      text: body,
      exp: true,
      raw: false,
      err: false
    }
  end

  defp minor(k, icon, label, summary, text) do
    t = String.trim(text)
    exp = String.contains?(t, "\n") or String.length(t) > String.length(summary) + String.length(label) + 12
    %{kind: :minor, k: k, icon: icon, label: label, summary: summary, text: text, exp: exp, raw: false, err: false}
  end

  defp cap(""), do: nil
  defp cap(s), do: s |> String.replace("_", " ") |> String.capitalize()

  defp redundant("access", b), do: Regex.match?(~r/^Lili (started|cancelled the proposal) /, b)
  defp redundant("session_delta", b), do: Regex.match?(~r/^✔ \S+ complete\b/u, b)
  defp redundant("action", b), do: Regex.match?(~r/\(post p_[0-9A-Za-z]+\)/, b)

  defp redundant("ledger_delta", b) do
    ch = b |> String.split("\n") |> Enum.filter(&Regex.match?(~r/^\s*[+\-−~]\s/u, &1)) |> Enum.map(&String.trim/1)
    ch != [] and Enum.all?(ch, &Regex.match?(~r/^\+ agreement \[[^\]]+\] Build spec .* approved\s*$/, &1))
  end

  defp redundant(_, _), do: false

  def trace_view(text) do
    t = if String.contains?(text, "\n"), do: text |> String.split() |> Enum.join(" "), else: text

    case Regex.run(~r/^trace: Lili → (\S+)\s*(.*?)(?:\s\[([^\]]+)\])?$/su, t) do
      nil ->
        nil

      m ->
        who = Enum.at(m, 1)
        what = String.trim(Enum.at(m, 2))
        ref = Enum.at(m, 3) || ""
        w = what |> String.trim("\"") |> String.trim_leading()

        if String.starts_with?(w, ["[polianka", "Resume your task.", "rejected \""]) do
          %{kind: :hidden}
        else
          said = String.length(what) >= 2 and String.starts_with?(what, "\"") and String.ends_with?(what, "\"")
          %{kind: :trace, who: who, text: if(said, do: String.slice(what, 1..-2//1), else: what), ref: ref, said: said}
        end
    end
  end

  defp err_short(raw) do
    raw = raw |> String.split() |> Enum.join(" ")

    case Regex.run(~r/^(\d{3})\b/, raw) do
      [_, code] when is_binary(code) ->
        if String.contains?(raw, "{") do
          rest = raw |> String.slice(3..-1//1) |> String.trim()

          case JSON.decode(rest) do
            {:ok, %{"error" => %{} = e}} ->
              String.trim("#{code} #{if e["type"], do: String.replace(e["type"], "_", " "), else: e["message"]}")

            _ ->
              code <> " error"
          end
        else
          shorten(raw)
        end

      _ ->
        raw =
          case :binary.match(raw, "{") do
            {i, _} -> raw |> binary_part(0, i) |> String.trim()
            :nomatch -> raw
          end

        shorten(raw)
    end
  end

  defp shorten(raw) do
    s = raw |> String.split(".:") |> hd() |> String.trim_trailing(".")
    if String.length(s) <= 70, do: s, else: String.slice(s, 0, 69) <> "…"
  end

  @doc "First n non-empty lines with markdown syntax stripped, joined with ' · '."
  def preview(text, n \\ 2, max \\ 240) do
    s =
      (text || "")
      |> String.split("\n")
      |> Stream.map(fn ln ->
        Regex.replace(~r/(^\s{0,3}(\#{1,6}|[-*+]|\d+[.)]|>)\s+)|[*_`~]|\[([^\]]*)\]\([^)]*\)/, ln, fn
          _, _, _, label -> label
        end)
        |> String.trim()
      end)
      |> Stream.reject(&(&1 == ""))
      |> Enum.take(n)
      |> Enum.join(" · ")

    if String.length(s) <= max, do: s, else: String.slice(s, 0, max - 1) <> "…"
  end

  @doc "One-line summary of a tool call's args (the summary row's `.targs`)."
  defdelegate tool_key(name, args, summary), to: ToolSummary

  @doc "One short outcome for a finished tool row (see `PoliankaWeb.SessionLive.ToolSummary.tool_outcome/3`)."
  defdelegate tool_outcome(name, out, err?), to: ToolSummary

  @doc "The pass/fail summary of a test run's output (pytest, cargo, ExUnit), or nil."
  defdelegate test_outcome(t), to: ToolSummary
end
