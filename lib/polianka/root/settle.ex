defmodule Polianka.Root.Settle do
  @moduledoc "Turn-settle heuristics (port of runtime/settle.ts saysWaiting/waitingWhy). Pure."
  alias Polianka.Root.Text

  @waiting ~r/\b(waiting\s+(for|on)|still\s+waiting|will\s+(wait|check\s+back|resume|continue|report|post|make)\b|i['’]?ll\s+(check|wait|report|post|make|resume|continue|come\s+back|pick\s+(it|this)\s+up)|when\s+(it|they|that|this|the\s+\w+)\s+(finish|complete|end|is\s+done|are\s+done)|once\s+(it|they|that|the\s+\w+)\s+(finish|complete|end|is\s+done|are\s+done)|(registered|armed|set\s+up)\s+(a\s+|the\s+)?watch|watch(es)?\s+(is|are)\s+(registered|armed|running))/iu

  @doc "Does a short final message say the agent is waiting on something?"
  def says_waiting(t) when is_binary(t) do
    t = String.trim(t)
    n = Text.js_length(t)
    n > 0 and n <= 800 and Regex.match?(@waiting, t)
  end

  def says_waiting(_), do: false

  @doc "Why a turn end is not final, or nil. Keys: finalReport, watches, asks, kids, replies, text (string or atom keys)."
  def waiting_why(s) do
    g = fn k -> s[k] || s[String.to_atom(k)] end
    if g.("finalReport") do
      nil
    else
      parts =
        [cnt(g.("watches"), "a watch", "watches"), cnt(g.("asks"), "an ask", "asks"), cnt(g.("kids"), "a session", "sessions"),
         if((g.("replies") || 0) > 0, do: "a reply")]
        |> Enum.reject(&is_nil/1)

      parts = if parts == [] and says_waiting(g.("text")), do: ["a run"], else: parts
      if parts == [], do: nil, else: Enum.join(parts, ", ")
    end
  end

  defp cnt(n, one, many) do
    n = n || 0
    cond do
      n <= 0 -> nil
      n == 1 -> one
      true -> "#{n} #{many}"
    end
  end
end

defmodule Polianka.Root.Outstanding do
  @moduledoc "Outstanding-work summary (port of runtime/outstanding.ts). Facts use the TS camelCase string keys."

  defp plural(n, one, many \\ nil), do: "#{n} #{if n == 1, do: one, else: many || one <> "s"}"
  defp first3(xs), do: Enum.join(Enum.take(xs, 3), ", ") <> if(length(xs) > 3, do: ", …", else: "")
  defp l(f, k), do: f[k] || []

  def outstanding_work(f) do
    watches = l(f, "watches")
    live = live_names(watches)
    guarded_only = watches != [] and live == []
    jobs = l(f, "jobs")
    agents = l(f, "agents")
    children = l(f, "children")
    waiting = l(f, "waiting")
    lost = l(f, "lostJobs")
    dirty = l(f, "dirty")
    intents = l(f, "intents")
    q = f["queued"] || 0

    reasons =
      [
        case live do
          [] -> nil
          [w] -> "watch #{w}"
          ws -> "#{plural(length(ws), "watch", "watches")} (#{first3(ws)})"
        end,
        if(jobs != [], do: plural(length(jobs), "running job")),
        if(agents != [], do: plural(length(agents), "sub-agent")),
        if(children != [], do: "child #{first3(children)}"),
        if(waiting != [], do: "waiting on #{first3(waiting)}"),
        if(lost != [], do: "#{plural(length(lost), "background task")} lost with the host (#{lost |> Enum.take(3) |> Enum.join(", ")})"),
        if(dirty != [], do: "uncommitted changes in #{first3(dirty)}"),
        if(intents != [], do: plural(length(intents), "in-flight side effect")),
        if(f["tool"] not in [nil, ""], do: "#{f["tool"]} in flight"),
        if(q > 0, do: plural(q, "queued delivery", "queued deliveries"))
      ]
      |> Enum.reject(&is_nil/1)

    {resume, excluded} =
      cond do
        f["status"] == "complete" -> {false, "complete"}
        f["stoppedByLili"] && !f["humanInput"] -> {false, "lili_stopped"}
        reasons == [] -> {false, if(guarded_only, do: "guarded")}
        true -> {true, nil}
      end

    %{reasons: reasons, watches: live, resume: resume, excluded: excluded}
  end

  # watches are either names (strings) or %{"name", "hard"}; hard (guard) watches don't keep a session alive
  defp live_names(ws) do
    for w <- ws, name = watch_name(w), name != nil, do: name
  end

  defp watch_name(w) when is_binary(w), do: w
  defp watch_name(%{"hard" => true}), do: nil
  defp watch_name(%{"name" => n}), do: n
  defp watch_name(_), do: nil

  def in_process_work(f) do
    l(f, "jobs") != [] or l(f, "agents") != [] or f["tool"] not in [nil, ""] or l(f, "lostJobs") != [] or l(f, "dirty") != []
  end
end
