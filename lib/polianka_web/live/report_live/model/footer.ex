defmodule PoliankaWeb.ReportLive.Model.Footer do
  @moduledoc """
  The report footer blocks (choices, connected sessions, problems, compute) and cross-session links.
  """
  alias PoliankaWeb.ReportLive.Model.Util

  def ask(a) do
    ans = a["answer"]
    opts = if is_list(a["options"]), do: a["options"], else: []

    text =
      cond do
        a["status"] == "cancelled" ->
          "cancelled" <> if(a["cancel_reason"], do: ": #{a["cancel_reason"]}", else: "")

        a["status"] != "answered" or not is_map(ans) ->
          ""

        true ->
          lab =
            ans["option"] &&
              Enum.find_value(
                opts,
                ans["option"],
                &((is_map(&1) and &1["id"] == ans["option"]) && (&1["label"] || &1["id"]))
              )

          [lab, ans["text"]] |> Enum.reject(&is_nil/1) |> Enum.map_join(" · ", &to_string/1)
      end

    body = if is_map(a["body"]), do: a["body"]["text"] || a["body"]["md"], else: a["body"]

    %{
      id: a["id"],
      takeaway: a["takeaway"],
      status: a["status"],
      answer: text,
      body: body,
      created_at: a["created_at"],
      by: nil
    }
  end

  @doc """
  Footer blocks of the report (spec 1.5, 2.1): `choices` (ledger agreements and assumptions this session made plus
  its answered asks, newest first), `connected` (the session that started it and the ones it started), `problems`
  (failed watches and actions, an errored session, each with its resolution) and `compute` (job and watch counts).
  """
  def footer(raw) do
    node = Util.get(raw, :node) || %{}
    sessions = Enum.filter(Util.get(raw, :sessions) || [], &is_map/1)
    lk = links(raw)

    %{
      choices: choices(raw),
      connected: connected(node, sessions, lk),
      problems: problems(raw, node, sessions, lk),
      compute: compute(raw)
    }
  end

  defp choices(raw) do
    led = Enum.filter(Util.get(raw, :ledger) || [], &is_map/1)
    qids = MapSet.new(led, & &1["qid"])

    (for e <- led, e["status"] not in ~w(superseded rejected expired) do
       %{at: e["ts"], text: Util.one(e["text"]) || "", why: Util.one(e["why"]), who: who(e), id: e["id"]}
     end ++
       for a <- Util.get(raw, :asks) || [],
           a["status"] == "answered",
           not MapSet.member?(qids, a["id"]),
           # approvals and irreversible-action cards are permissions, not choices (they read as raw paths)
           not PoliankaWeb.InboxLive.approval?(a),
           not PoliankaWeb.InboxLive.irreversible?(a) do
         x = ask(a)

         %{
           at: a["closed_at"] || a["created_at"],
           text: "#{Util.one(a["takeaway"])} → #{x.answer}",
           why: nil,
           who: "you",
           id: a["id"]
         }
       end)
    |> Enum.sort_by(&(&1.at || ""), :desc)
  end

  defp who(e) do
    cond do
      e["type"] == "agreement" -> "you"
      e["status"] in ~w(confirmed active) and e["by_kind"] == "human" -> "you"
      e["status"] == "reverted" -> "withdrawn"
      true -> "assumed"
    end
  end

  defp sname(sessions, id) do
    case Enum.find(sessions, &(&1["id"] == id)) do
      nil -> "a session"
      s -> s["name"] || s["title"] || s["id"] || "a session"
    end
  end

  defp connected(node, sessions, lk) do
    nid = node["id"]
    name = fn s -> s["name"] || s["title"] || s["id"] end

    case Enum.find(sessions, &(&1["id"] == node["parent"] and node["parent"] != nil)) do
      nil -> []
      p -> [%{rel: "started by", name: name.(p), id: p["id"]}]
    end ++
      for(s <- sessions, nid != nil and s["parent"] == nid, do: %{rel: "started", name: name.(s), id: s["id"]}) ++
      for(
        l <- lk,
        nid != nil and l.from == nid,
        do: %{rel: "uses", name: "#{l.title} v#{l.claim_v} · #{sname(sessions, l.to)}", id: l.to}
      ) ++
      for(
        l <- lk,
        nid != nil and l.to == nid,
        do: %{rel: "used by", name: "#{sname(sessions, l.from)} (v#{l.claim_v} of #{l.title})", id: l.from}
      )
  end

  defp problems(raw, node, sessions, lk) do
    nid = node["id"]
    watches = Enum.filter(Util.get(raw, :watches) || [], &is_map/1)
    intents = Enum.filter(Util.get(raw, :intents) || [], &is_map/1)

    (for w <- watches, w["state"] in ~w(failed expired) do
       %{
         at: w["ended_at"] || w["updated_at"],
         text: "#{w["title"] || w["name"]} #{w["state"]}",
         res: Util.one(w["end_reason"] || w["last_digest"])
       }
     end ++
       for r <- intents, r["outcome"] == "failed" do
         %{
           at: r["ended_at"] || r["began_at"],
           text: "#{r["action"]} failed: #{String.slice(Util.one(r["summary"] || r["cmd"]) || "", 0, 120)}",
           res: Util.one(r["note"])
         }
       end ++
       errored(node) ++
       for(
         l <- lk,
         nid != nil and l.from == nid,
         PoliankaWeb.ReportLive.Links.stale?(l),
         do: %{at: l.at, text: PoliankaWeb.ReportLive.Links.stale_line(l), res: "from #{sname(sessions, l.to)}"}
       ))
    |> Enum.sort_by(&(&1.at || ""), :desc)
  end

  defp errored(node) do
    if node["status_reason"] == "errored" or node["status"] == "errored" or node["last_turn_outcome"] == "errored",
      do: [
        %{
          at: node["last_turn_at"] || node["updated_at"],
          text: "turn errored",
          res: if(node["status"] in ~w(working idle done complete), do: "recovered", else: nil)
        }
      ],
      else: []
  end

  defp compute(raw) do
    watches = Enum.filter(Util.get(raw, :watches) || [], &is_map/1)
    intents = Enum.filter(Util.get(raw, :intents) || [], &is_map/1)

    jobs =
      watches
      |> Enum.map(fn w ->
        s = if is_map(w["spec"]), do: w["spec"], else: %{}
        length(List.wrap(s["jobs"]))
      end)
      |> Enum.sum()

    subs = Enum.count(intents, &(&1["action"] == "compute_submit"))

    %{
      jobs: max(jobs, subs),
      watches: length(watches),
      running: Enum.count(watches, &(&1["state"] in ~w(armed running)))
    }
  end

  @doc "This topic's `uses` links (spec 1.6), from the topic-wide results and posts in raw."
  def links(raw),
    do:
      Util.get(raw, :links) ||
        PoliankaWeb.ReportLive.Links.uses(Util.get(raw, :topic_results) || [], Util.get(raw, :topic_posts) || [])
end
