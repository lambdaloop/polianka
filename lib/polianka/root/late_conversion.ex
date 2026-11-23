defmodule Polianka.Root.LateConversion do
  @moduledoc """
  R22 late conversion (TS root.ts lateConversion, 05 §4.3): when Lili goes away, open eligible
  question asks become assumptions on their recommended option(s).

  `plan(asks, opts)` is pure: it returns `%{events: [{type, node, payload}], delivers: [{sid, text}]}`.
  Options: `:forced` (forced away: no minimum age), `:now` (ms), `:min_age_ms` (default 600 s),
  `:away_min` (minutes since Lili's last input, or nil), `:ids` (`fn ask, i -> ledger id end`).
  """

  def plan(asks, opts \\ []) do
    forced = opts[:forced] == true
    now = opts[:now] || System.os_time(:millisecond)
    min_age = if forced, do: 0, else: opts[:min_age_ms] || 600_000
    rule = if forced, do: "presence:forced_away", else: "presence:timeout"
    ids = opts[:ids] || fn a, i -> "L_#{a["id"]}_#{i}" end

    asks
    |> Enum.filter(&eligible?(&1, now, min_age))
    |> Enum.reduce(%{events: [], delivers: []}, fn a, acc ->
      {evs, text} = convert(a, rule, ids, opts[:away_min])
      %{events: acc.events ++ evs, delivers: acc.delivers ++ [{a["session"] || a["node"], text}]}
    end)
  end

  @doc "TS eligibility: an open question with a recommendation, reversible, auto_assume not off, old enough."
  def eligible?(a, now, min_age) do
    a["status"] in [nil, "open"] and (a["kind"] || "question") == "question" and a["irreversible_class"] in [nil, ""] and
      a["auto_assume"] not in [false, 0] and is_binary(a["session"] || a["node"]) and old_enough?(a, now, min_age) and
      ((qs(a) != [] and Enum.all?(qs(a), &(rec_ids(&1) != []))) or (qs(a) == [] and rec_ids(a) != []))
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
  defp away(m), do: " for #{m} min"

  defp convert(a, rule, ids, away_min) do
    sid = a["session"] || a["node"]
    head = ~s|[polianka] No answer to #{a["id"]} "#{a["takeaway"]}" — Lili has been away#{away(away_min)}.|

    case qs(a) do
      [] ->
        [r] = rec_ids(a) |> Enum.take(1)
        lid = ids.(a, 0)
        evs = assumption(a, sid, lid, a["takeaway"], a["options"], [r], rule) ++
                [{"ask.answered", sid, %{"ask" => a["id"], "assumption" => lid,
                   "answer" => %{"option" => r, "text" => "auto: Lili away", "actor" => "auto", "via" => "socket"}}}]
        lbl = label(a["options"], r)
        {evs, head <> "\nProceed with your recommended option #{r}#{if lbl != r, do: " (#{lbl})", else: ""}; recorded as assumption #{lid} (FYI in her inbox)."}

      qs ->
        {evs, answers, lines} =
          qs
          |> Enum.with_index()
          |> Enum.reduce({[], %{}, []}, fn {q, i}, {evs, ans, lines} ->
            r = rec_ids(q)
            lid = ids.(a, i)
            qa = if q["multi"], do: %{"option" => nil, "options" => r, "text" => nil}, else: %{"option" => hd(r), "text" => nil}
            line = ~s|- #{q["id"]} "#{q["question"]}": #{Enum.map_join(r, ", ", &label(q["options"], &1))} (assumption #{lid})|
            {evs ++ assumption(a, sid, lid, q["question"], q["options"], r, rule), Map.put(ans, q["id"], qa), lines ++ [line]}
          end)

        ev = {"ask.answered", sid, %{"ask" => a["id"], "answer" => %{"option" => nil, "text" => "auto: Lili away", "answers" => answers, "actor" => "auto", "via" => "socket"}}}
        {evs ++ [ev], head <> "\nProceed with your recommended option for each question (recorded as assumptions, FYI in her inbox):\n" <> Enum.join(lines, "\n")}
    end
  end

  defp assumption(a, sid, lid, question, opts, r, rule) do
    labels = Enum.map_join(r, ", ", &label(opts, &1))
    text = String.slice(String.replace("Assumed #{labels} — #{question}", ~r/\s+/, " "), 0, 300)
    why = %{"by" => "rule", "rule" => rule, "summary" => "no answer while Lili away; recommended #{Enum.join(r, ", ")}"}

    entry = %{"id" => lid, "type" => "assumption", "text" => text, "status" => "active", "tags" => [],
              "links" => [%{"kind" => "session", "ref" => sid}, %{"kind" => "ask", "ref" => a["id"]}],
              "by" => %{"kind" => "system", "node" => sid, "via" => "tool"}, "why" => why,
              "fields" => %{"question" => question, "options" => opts, "chosen" => Enum.join(r, ","), "reversible" => true,
                            "meanwhile" => a["meanwhile"], "ask_like_ref" => a["id"]}}

    [{"ledger.appended", sid, %{"kind" => "entry", "entry" => entry}},
     {"assumption.made", sid, %{"ledger_id" => lid, "session" => sid, "ask" => a["id"], "chosen" => r,
       "ask_like" => %{"options" => opts, "chosen" => Enum.join(r, ",")}, "why" => why}}]
  end
end
