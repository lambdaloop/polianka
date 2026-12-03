defmodule PoliankaWeb.TopicLive.Overview do
  @moduledoc """
  Topic Overview tables (spec 2.3): per-session stats ("N claims · M commits", done-when "d/n", last activity),
  the claims of the whole topic newest first, and the topic's decisions (agreements and assumptions).
  Pure: `build/1` takes `Read.overview/2` output.
  """
  alias PoliankaWeb.ReportLive.{Git, Model}

  @doc "Topic sessions with their spawn thread label and task merged in."
  def sessions(raw) do
    sp = raw[:spawns] || %{}

    for s <- raw[:sessions] || [], is_map(s) do
      x = sp[s["id"]] || %{}

      s
      |> Map.put_new("thread", x["thread"])
      |> Map.update("task_excerpt", x["task"], &if(&1 in [nil, ""], do: x["task"], else: &1))
    end
  end

  def build(raw) do
    sessions = sessions(raw)
    names = Map.new(sessions, &{&1["id"], PoliankaWeb.TopicLive.Threads.name(&1)})

    claims =
      Model.chat_items(raw[:posts] || [], raw[:results] || [], raw[:attachments] || [], all: true)
      |> Enum.filter(&(&1.kind == "result"))
      |> Enum.map(&Map.put(&1, :node_name, names[&1.node]))
      |> answer_first(raw[:reports] || [])

    wts = Enum.group_by(Enum.filter(raw[:worktrees] || [], &is_map/1), & &1["node"])
    dws = done_whens(raw[:reports] || [], raw[:blocks] || [])
    stats = stats(sessions, claims, wts, dws)

    stale =
      for l <- PoliankaWeb.ReportLive.Links.uses(raw[:results] || [], raw[:posts] || []),
          PoliankaWeb.ReportLive.Links.stale?(l),
          do: %{
            at: l.at,
            node: l.from,
            text: "#{names[l.from] || "a session"} #{PoliankaWeb.ReportLive.Links.stale_line(l)}"
          }

    answer =
      claims
      |> Enum.filter(&(&1.cl.state == "current"))
      |> Enum.reduce(%{}, fn c, acc -> Map.put_new(acc, c.node, %{id: c.id, text: c.takeaway}) end)

    threads = threads(sessions, raw, stats, claims, answer, dws)

    %{
      stats: stats,
      claims: claims,
      decisions: decisions(raw[:ledger] || [], names),
      stale: stale,
      threads: threads,
      waits: waits(raw[:inbox] || [], names)
    }
  end

  defp stats(sessions, claims, wts, dws) do
    ncl = claims |> Enum.filter(&(&1.cl.state == "current")) |> Enum.frequencies_by(& &1.node)

    Map.new(sessions, fn s ->
      id = s["id"]
      dw = Map.get(dws, id, [])
      live = Enum.reject(dw, &(&1["state"] == "dropped"))

      {id,
       %{
         claims: Map.get(ncl, id, 0),
         commits: length(Git.commits(Map.get(wts, id, []))),
         dw: if(live == [], do: nil, else: "#{Enum.count(live, &(&1["state"] == "done"))}/#{length(live)}"),
         last: s["last_update_at"] || s["updated_at"]
       }}
    end)
  end

  defp threads(sessions, raw, stats, claims, answer, dws) do
    last = Map.new(stats, fn {id, st} -> {id, st.last} end) |> Map.reject(fn {_, v} -> is_nil(v) end)
    themes = PoliankaWeb.TopicLive.Threads.themes(raw[:themes] || []) ++ (raw[:auto_themes] || [])

    PoliankaWeb.TopicLive.Threads.build(sessions, raw[:manager], last, answer, themes)
    |> Enum.map(fn th ->
      ids = MapSet.new(th.sessions, & &1["id"])

      th
      |> Map.put(:chips, chips(th.sessions, dws))
      |> Map.put(:claims, Enum.filter(claims, &(MapSet.member?(ids, &1.node) and &1.cl.state == "current")))
    end)
  end

  @doc """
  Pipeline chips of a thread: the done-when items of its newest session that has any, `:on` when done,
  `:now` for the first open one, `:todo` after it.
  """
  def chips(sessions, dws) do
    dw =
      Enum.find_value(sessions, fn s ->
        case Enum.reject(Map.get(dws, s["id"], []), &(&1["state"] == "dropped")) do
          [] -> nil
          l -> l
        end
      end) || []

    {cs, _} =
      Enum.map_reduce(dw, false, fn d, seen ->
        t = d["text"] |> to_string() |> String.split(~r/[.;:(]/, parts: 2) |> hd() |> String.trim()
        t = if String.length(t) > 28, do: String.slice(t, 0, 27) <> "…", else: t

        cond do
          d["state"] == "done" -> {%{text: t, st: :on}, seen}
          not seen -> {%{text: t, st: :now}, true}
          true -> {%{text: t, st: :todo}, seen}
        end
      end)

    cs
  end

  @doc """
  Waits on you: the topic's open blocking inbox items, newest first. Versions of one proposal (same session
  and kind) fold into the newest with a count of the older ones, so a superseded suggestion never shows
  next to its successor.
  Callers drop the items of manager-routed asks first (`Polianka.Projection.Inbox.items_for_lili/2`).
  """
  def waits(items, names) do
    items
    |> Enum.filter(
      &(is_map(&1) and &1["state"] == "open" and PoliankaWeb.InboxLive.card_type(&1) in [:approve, :decide, :problem])
    )
    |> Enum.group_by(fn it -> if it["source_type"] == "proposal", do: {it["node"], it["subkind"]}, else: it["id"] end)
    |> Enum.map(fn {_, vs} ->
      [it | older] = Enum.sort_by(vs, &(&1["created_at"] || ""), :desc)

      %{
        id: it["id"],
        text: it["takeaway"] || "",
        kind: kind_word(it),
        node: it["node"],
        name: names[it["node"]],
        at: it["created_at"],
        older: length(older)
      }
    end)
    |> Enum.sort_by(&(&1.at || ""), :desc)
  end

  defp kind_word(%{"source_type" => "proposal", "subkind" => s}) when is_binary(s),
    do: s |> String.split(":") |> List.last() |> String.replace("_", " ")

  defp kind_word(%{"source_type" => t}) when t in ["ask", "dialog"], do: "decision"
  defp kind_word(%{"source_type" => t}) when is_binary(t), do: String.replace(t, "_", " ")
  defp kind_word(_), do: "item"

  @doc "Older-version folding for any inbox list: drops proposals that a newer one from the same session and kind replaces."
  def latest_versions(items) do
    newest =
      items
      |> Enum.filter(&(&1["source_type"] == "proposal"))
      |> Enum.group_by(&{&1["topic"], &1["node"], &1["subkind"]})
      |> Map.new(fn {k, vs} -> {k, vs |> Enum.max_by(&(&1["created_at"] || "")) |> Map.get("id")} end)

    Enum.filter(
      items,
      &(&1["source_type"] != "proposal" or newest[{&1["topic"], &1["node"], &1["subkind"]}] == &1["id"])
    )
  end

  @doc """
  Answer-first order: sessions by their newest claim, and inside a session the claims its report
  answer cites (`Model.answer_ids/2`) first, then the rest newest first. Cited claims get `ans: true`.
  """
  def answer_first(claims, reports) do
    docs =
      for r <- reports, is_map(r), is_map(r["report"]), into: %{}, do: {r["session"], r["report"]}

    claims
    |> Enum.group_by(& &1.node)
    |> Enum.map(fn {node, items} ->
      ans = MapSet.new(Model.answer_ids(Map.get(docs, node, %{}), items))
      items = Enum.map(items, &Map.put(&1, :ans, MapSet.member?(ans, &1.id)))
      newest = items |> Enum.map(&(&1.at || "")) |> Enum.max(fn -> "" end)

      {newest,
       Enum.sort_by(items, &{!&1.ans, &1.at || ""}, fn {a1, t1}, {a2, t2} ->
         if a1 == a2, do: t1 >= t2, else: a1 <= a2
       end)}
    end)
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.flat_map(&elem(&1, 1))
  end

  @doc "Stat line of a session row: \"2 claims · 3 commits · 4/5\" (empty parts dropped)."
  def line(nil), do: ""

  def line(st) do
    [
      st.claims > 0 && "#{st.claims} claim#{if st.claims != 1, do: "s"}",
      st.commits > 0 && "#{st.commits} commit#{if st.commits != 1, do: "s"}",
      st.dw && "done #{st.dw}"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp done_whens(reports, blocks) do
    from_blocks =
      for b <- blocks, is_map(b), b["kind"] == "now", into: %{} do
        body = if is_map(b["body"]), do: b["body"], else: %{}
        {b["session"], Model.done_when(body, nil)}
      end

    from_docs =
      for r <- reports,
          is_map(r),
          doc = r["report"],
          is_map(doc),
          nb = Enum.find(List.wrap(doc["blocks"]), &(is_map(&1) and &1["kind"] == "now")),
          into: %{} do
        {r["session"], Model.done_when(nb, nil)}
      end

    Map.merge(from_blocks, from_docs)
  end

  defp decisions(ledger, names) do
    for e <- ledger, is_map(e), e["type"] in ~w(agreement assumption), e["status"] in ~w(active confirmed) do
      who =
        cond do
          e["type"] == "agreement" or e["by_kind"] == "human" -> "you"
          true -> "assumed by " <> to_string(names[e["by_node"]] || "a session")
        end

      %{
        id: e["id"],
        at: e["ts"],
        text: Model.one(e["text"]) || "",
        who: who,
        assumed: e["type"] == "assumption" and e["by_kind"] != "human",
        node: e["by_node"]
      }
    end
    |> Enum.sort_by(&(&1.at || ""), :desc)
  end
end
