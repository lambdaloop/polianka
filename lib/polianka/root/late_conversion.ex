defmodule Polianka.Root.LateConversion do
  @moduledoc """
  R13 ask timeout (was R22 late conversion): an open, reversible question ask that got no answer in
  10 min becomes an assumption on its recommended option(s); presence plays no part. Irreversible
  asks keep waiting.

  `plan(asks, opts)` is pure: it returns `%{events: [{type, node, payload}], delivers: [{sid, text}]}`.
  Options: `:forced` (forced away: no minimum age), `:now` (ms), `:min_age_ms` (default 600 s),
  `:away_min` (minutes since Lili's last input, or nil), `:ids` (`fn ask, i -> ledger id end`).
  """

  def plan(asks, opts \\ []) do
    forced = opts[:forced] == true
    now = opts[:now] || System.os_time(:millisecond)
    min_age = if forced, do: 0, else: opts[:min_age_ms] || 600_000
    rule = if forced, do: "presence:forced_away", else: "ask:timeout"
    ids = opts[:ids] || fn a, i -> "L_#{a["id"]}_#{i}" end

    asks
    |> Enum.filter(&eligible?(&1, now, min_age))
    |> Enum.reduce(%{events: [], delivers: []}, fn a, acc ->
      {evs, text} = convert(a, rule, ids, opts[:away_min])
      %{events: acc.events ++ evs, delivers: acc.delivers ++ [{a["session"] || a["node"], text}]}
    end)
  end

  @doc "TS eligibility: an open question with a recommendation, reversible, auto_assume not off, old enough, not the manager's."
  def eligible?(a, now, min_age) do
    open_question?(a) and not approval_card?(a) and a["auto_assume"] not in [false, 0] and
      is_binary(a["session"] || a["node"]) and old_enough?(a, now, min_age) and recommended?(a)
  end

  # an access, gate or manager-routed card is an approval: a timer never answers it
  defp approval_card?(a),
    do: is_map(a["access"]) or a["gate"] != nil or a["action"] != nil or a["route"] not in [nil, ""]

  defp open_question?(a) do
    a["status"] in [nil, "open"] and (a["kind"] || "question") == "question" and
      a["irreversible_class"] in [nil, ""]
  end

  defp recommended?(a) do
    (qs(a) != [] and Enum.all?(qs(a), &(rec_ids(&1) != []))) or (qs(a) == [] and rec_ids(a) != [])
  end

  defp old_enough?(_a, _now, 0), do: true

  defp old_enough?(a, now, min_age) do
    case DateTime.from_iso8601(to_string(a["created_at"])) do
      {:ok, t, _} -> now - DateTime.to_unix(t, :millisecond) >= min_age
      _ -> false
    end
  end

  defp qs(a), do: if(is_list(a["questions"]), do: a["questions"], else: [])

  defp rec_ids(q) do
    case q["recommended"] do
      l when is_list(l) -> Enum.map(l, &to_string/1)
      r when r in [nil, ""] -> []
      r -> [to_string(r)]
    end
  end

  defp label(opts, id), do: Enum.find_value(opts || [], id, &(to_string(&1["id"]) == id && (&1["label"] || id)))

  defp away(nil), do: ""
  defp away(m), do: " (Lili idle #{m} min)"

  defp convert(a, rule, ids, away_min) do
    sid = a["session"] || a["node"]
    head = ~s|[polianka] No answer to #{a["id"]} "#{a["takeaway"]}" after 10 min#{away(away_min)}.|

    case qs(a) do
      [] -> convert_single(a, rule, ids, sid, head)
      qs -> convert_questions(a, qs, rule, ids, sid, head)
    end
  end

  defp convert_single(a, rule, ids, sid, head) do
    [r] = rec_ids(a) |> Enum.take(1)
    lid = ids.(a, 0)

    evs =
      assumption(a, sid, lid, a["takeaway"], a["options"], [r], rule) ++
        [
          {"ask.answered", sid,
           %{
             "ask" => a["id"],
             "assumption" => lid,
             "answer" => %{
               "option" => r,
               "text" => "auto: no answer in 10 min",
               "actor" => "auto",
               "via" => "socket"
             }
           }}
        ]

    lbl = label(a["options"], r)

    {evs,
     head <>
       "\nProceed with your recommended option #{r}#{if lbl != r, do: " (#{lbl})", else: ""}; recorded as assumption #{lid}. Lili sees it in Needs you and can change it; if she does you get a message and redo what depended on it."}
  end

  defp convert_questions(a, qs, rule, ids, sid, head) do
    {evs, answers, lines} =
      qs
      |> Enum.with_index()
      |> Enum.reduce({[], %{}, []}, fn {q, i}, {evs, ans, lines} ->
        r = rec_ids(q)
        lid = ids.(a, i)

        qa =
          if q["multi"],
            do: %{"option" => nil, "options" => r, "text" => nil},
            else: %{"option" => hd(r), "text" => nil}

        line =
          ~s|- #{q["id"]} "#{q["question"]}": #{Enum.map_join(r, ", ", &label(q["options"], &1))} (assumption #{lid})|

        {evs ++ assumption(a, sid, lid, q["question"], q["options"], r, rule), Map.put(ans, q["id"], qa),
         lines ++ [line]}
      end)

    ev =
      {"ask.answered", sid,
       %{
         "ask" => a["id"],
         "answer" => %{
           "option" => nil,
           "text" => "auto: no answer in 10 min",
           "answers" => answers,
           "actor" => "auto",
           "via" => "socket"
         }
       }}

    {evs ++ [ev],
     head <>
       "\nProceed with your recommended option for each question (recorded as assumptions; Lili can change them in Needs you, and you get a message if she does):\n" <>
       Enum.join(lines, "\n")}
  end

  defp body_text(%{} = b), do: b["text"] || b["md"]
  defp body_text(b), do: b

  defp assumption(a, sid, lid, question, opts, r, rule) do
    why = %{
      "by" => "rule",
      "rule" => rule,
      "summary" => "no answer in 10 min; went ahead with the recommended #{Enum.join(r, ", ")}"
    }

    [
      {"ledger.appended", sid,
       %{"kind" => "entry", "entry" => assumption_entry(a, sid, lid, {question, opts, r}, why)}},
      {"assumption.made", sid,
       %{
         "ledger_id" => lid,
         "session" => sid,
         "ask" => a["id"],
         "chosen" => r,
         "ask_like" => %{"options" => opts, "chosen" => Enum.join(r, ",")},
         "why" => why
       }}
    ]
  end

  defp assumption_entry(a, sid, lid, {question, opts, r}, why) do
    labels = Enum.map_join(r, ", ", &label(opts, &1))
    text = String.slice(String.replace("went ahead with #{labels} — #{question}", ~r/\s+/, " "), 0, 300)

    %{
      "id" => lid,
      "type" => "assumption",
      "text" => text,
      "status" => "active",
      "tags" => [],
      "links" => [%{"kind" => "session", "ref" => sid}, %{"kind" => "ask", "ref" => a["id"]}],
      "by" => %{"kind" => "system", "node" => sid, "via" => "tool"},
      "why" => why,
      "fields" => %{
        "question" => question,
        "options" => opts,
        "chosen" => Enum.join(r, ","),
        "reversible" => true,
        "meanwhile" => a["meanwhile"],
        "ask_like_ref" => a["id"],
        # the assumed popup (Controls.SessionCards) shows the question and lets Lili change it
        "body" => body_text(a["body"]),
        "allow_free_text" => a["allow_free_text"]
      }
    }
  end
end
