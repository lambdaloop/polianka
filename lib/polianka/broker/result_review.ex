defmodule Polianka.Broker.ResultReview do
  @moduledoc """
  Lili's review of a result (TS resultsrt.ts `review` + `acceptFact`, 07 §3.5, G43).

  Pure: `review/3` takes the command, a row reader (`table -> [row]`) and the time, and returns
  the events to record plus the owner's feedback note, or a refusal. The topic server records the
  events; the edge delivers the note (`deliver`/`owner` ride on the command args).

  Events: `result.reviewed` (always), `result.updated` (supersede), `ledger.appended` for the
  pinned fact (accepting) or a revert of it (leaving accepted) and the ledger result entry's
  review status.
  """

  @type ev :: %{type: String.t(), node: String.t() | nil, payload: map}

  @spec review(map, (String.t() -> [map]), String.t()) ::
          {:ok, [ev], %{owner: String.t() | nil, deliver: String.t() | nil, status: String.t(), fact: String.t() | nil}}
          | {:error, term}
  def review(cmd, rows, now) do
    a = cmd["args"] || %{}
    results = rows.("results")
    r = Enum.find(results, &(&1["id"] == to_string(a["result"] || "")))
    status = to_string(a["status"] || "")
    note = blank_nil(a["note"])
    sup = blank_nil(a["superseded_by"])
    nx = sup && Enum.find(results, &(&1["id"] == sup))
    prev = r && r["status"]

    cond do
      cmd["actor"] not in [nil, "human"] ->
        {:error, :human_only}

      r == nil ->
        {:error, {:invalid_args, "unknown_result"}}

      status not in ~w(accepted rejected unreview) ->
        {:error, {:invalid_args, "status: accepted|rejected|unreview"}}

      sup && (nx == nil or (nx["topic"] && r["topic"] && nx["topic"] != r["topic"])) ->
        {:error, {:invalid_args, "unknown_result"}}

      prev == "rejected" and status == "accepted" and note == nil and sup == nil ->
        {:error, {:invalid_args, "note required to flip a reviewed result"}}

      prev == "superseded" and status != "unreview" and sup == nil ->
        {:error, {:refused, "stale_transition", %{"status" => prev, "applied" => false}}}

      true ->
        apply_review(r, results, rows, status, note, sup, prev, cmd, now)
    end
  end

  defp apply_review(r, results, rows, status, note, sup, prev, cmd, now) do
    next = next_status(r, status, prev)
    final = if sup, do: "superseded", else: next
    verdict = %{"accepted" => "accept", "rejected" => "reject"}[status] || "unreview"
    review = %{"by" => "human", "verdict" => verdict, "status_after" => final, "note" => note, "at" => now}
    ledger = rows.("ledger_entries")

    unaccept = unaccept_evs(r, ledger, prev, next, now)

    {fact, fact_evs} =
      if next == "accepted" and sup == nil and (r["key"] == true or status == "accepted"),
        do: accept_fact(r, results, ledger, now),
        else: {nil, []}

    by = %{"kind" => "human", "node" => nil, "via" => cmd["via"] || "web"}
    le_evs = ledger_result_evs(r, ledger, by, note, final, now)
    reviewed = reviewed_ev(r, final, if(fact, do: Map.put(review, "fact", fact), else: review))
    updated = superseded_evs(r, sup, final)

    deliver =
      if status != "unreview" and not (status == "accepted" and r["key"] != true and note == nil),
        do: feedback(r, results, status, note, sup, fact)

    {:ok, unaccept ++ fact_evs ++ le_evs ++ [reviewed] ++ updated,
     %{owner: r["node"], deliver: deliver, status: final, fact: fact}}
  end

  # the ledger result entry of the result carries its review status
  defp ledger_result_evs(r, ledger, by, note, final, now) do
    le =
      Enum.find(
        ledger,
        &(&1["type"] == "result" and get_in(&1, ["fields", "result"]) == r["id"] and &1["status"] == "active")
      )

    if le, do: [status_ev(r["node"], le["id"], "review", by, note, %{"review_status" => final}, now)], else: []
  end

  defp reviewed_ev(r, final, review) do
    %{type: "result.reviewed", node: r["node"], payload: %{"result" => r["id"], "status" => final, "review" => review}}
  end

  defp superseded_evs(_r, nil, _final), do: []
  defp superseded_evs(_r, false, _final), do: []

  defp superseded_evs(r, sup, final) do
    [
      %{
        type: "result.updated",
        node: r["node"],
        payload: %{"result" => r["id"], "patch" => %{"superseded_by" => sup, "status" => final}}
      }
    ]
  end

  defp next_status(r, status, prev) do
    cond do
      status != "unreview" ->
        status

      prev != "superseded" ->
        "accepted"

      true ->
        h = (r["reviews"] || []) |> Enum.reverse() |> Enum.find(&(&1["by"] == "human"))
        if h && h["status_after"] not in [nil, "superseded"], do: h["status_after"], else: "accepted"
    end
  end

  defp unaccept_evs(r, ledger, prev, next, now) do
    if prev == "accepted" and next != "accepted" and active?(ledger, r["accepted_fact"]) do
      sys = %{"kind" => "system", "node" => nil, "via" => "result_unaccept"}
      [status_ev(r["node"], r["accepted_fact"], "revert", sys, "result #{r["id"]} #{next}", nil, now)]
    else
      []
    end
  end

  # acceptFact: a pinned ledger fact linked to the result; supersedes the older result's fact
  defp accept_fact(r, results, ledger, now) do
    if active?(ledger, r["accepted_fact"]) do
      {r["accepted_fact"], []}
    else
      old = r["supersedes"] && Enum.find(results, &(&1["id"] == r["supersedes"]))
      old_fact = old && old["accepted_fact"]
      id = "L" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

      e = %{
        "id" => id,
        "type" => "fact",
        "text" => String.slice(to_string(r["claim"]), 0, 300),
        "pinned" => true,
        "links" => [%{"kind" => "result", "ref" => r["id"]}],
        "tags" => [],
        "status" => "active",
        "ts" => now,
        "topic" => r["topic"],
        "source" => %{"by" => "auto", "node" => r["node"], "msg" => nil, "quote" => nil},
        "by" => %{"kind" => "system", "node" => nil, "via" => "result_accept"},
        "why" => %{"by" => "rule", "rule" => "result_accept", "summary" => "Lili accepted #{r["id"]}"}
      }

      e =
        if active?(ledger, old_fact),
          do: Map.merge(e, %{"supersedes" => old_fact, "supersede_reason" => "result #{r["id"]} accepted"}),
          else: e

      {id, [%{type: "ledger.appended", node: r["node"], payload: %{"kind" => "entry", "entry" => e}}]}
    end
  end

  defp status_ev(node, target, op, by, note, data, now) do
    s = %{"target" => target, "op" => op, "by" => by, "note" => note, "ts" => now}
    s = if data, do: Map.put(s, "data", data), else: s
    %{type: "ledger.appended", node: node, payload: %{"kind" => "status", "status" => s}}
  end

  # 07 §5.4 polianka.review_feedback, anchored to the result and its version
  defp feedback(r, results, status, note, sup, fact) do
    ver = version(r, results)
    verb = if sup, do: "marked superseded", else: status

    reason =
      cond do
        note -> " — reason: \"#{note}\""
        status == "rejected" -> " (no reason given)"
        true -> ""
      end

    [
      "[re: result #{r["id"]} v#{ver}] [polianka] Lili #{verb} your result #{r["id"]}: \"#{r["claim"]}\"#{reason}.",
      (status == "accepted" and fact) && "It is now ledger fact #{fact}; treat it as established.",
      status == "rejected" &&
        "Do not build on it. If the note points to a mistake, fix it and post a corrected result with supersedes: #{r["id"]}.",
      (status == "rejected" and note != nil) &&
        "If her reason generalizes, draft one narrow rule with hub_rule{text, source_ref: \"result #{r["id"]} v#{ver}\"}; she keeps or drops it."
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
  end

  defp version(r, results), do: version(r, results, 1, 0)

  defp version(%{"supersedes" => s}, results, v, n) when is_binary(s) and n < 50 do
    case Enum.find(results, &(&1["id"] == s)) do
      nil -> v + 1
      p -> version(p, results, v + 1, n + 1)
    end
  end

  defp version(_, _, v, _), do: v

  defp active?(_ledger, nil), do: false
  defp active?(ledger, id), do: Enum.any?(ledger, &(&1["id"] == id and &1["status"] == "active"))

  defp blank_nil(v) when is_binary(v),
    do:
      (case String.trim(v) do
         "" -> nil
         t -> t
       end)

  defp blank_nil(_), do: nil
end
