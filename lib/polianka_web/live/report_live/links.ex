defmodule PoliankaWeb.ReportLive.Links do
  @moduledoc """
  Links between sessions (spec 1.6), derived from hub state: a result or post that cites another
  session's result id `uses` that claim at the cited version. When the claim has a newer version,
  the use is stale: the dependent session gets a Problems line and the topic a dim line.
  """

  @doc """
  All `uses` links in a topic: `[%{from, to, claim_id, claim_v, cur_v, kind, reason, title, at}]`,
  from = the citing session, to = the claim's session. One link per (from, claim), at the newest cited version.
  """
  def uses(results, posts) do
    results = Enum.filter(results || [], &is_map/1)
    by = Map.new(results, &{&1["id"], &1})

    chains =
      for h <- heads(results),
          into: %{},
          do:
            (
              c = chain(by, h)
              {hd(c)["id"], c}
            )

    idx =
      for {cid, c} <- chains, {x, v} <- Enum.with_index(c, 1), into: %{}, do: {x["id"], {cid, v, List.last(c)["node"]}}

    citers =
      for(r <- results, do: {r["node"], r["created_at"], text(Map.take(r, ~w(provenance detail claim evidence)))}) ++
        for p <- Enum.filter(posts || [], &is_map/1),
            do: {p["node"], p["created_at"], text(Map.take(p, ~w(text takeaway)))}

    # one pass over each citing text: its id-like tokens are looked up in `idx` (a scan of every
    # result id against every text was quadratic in the size of the topic)
    for {from, at, t} <- citers,
        from != nil,
        tok <- tokens(t),
        {cid, v, owner} <- List.wrap(idx[tok]),
        from != owner do
      {from, cid, v, at}
    end
    |> Enum.group_by(fn {from, cid, _, _} -> {from, cid} end)
    |> Enum.map(&use_link(&1, chains))
    |> Enum.sort_by(&(&1.at || ""), :desc)
  end

  # one link per (citing session, claim) from the newest cited version
  defp use_link({{from, cid}, l}, chains) do
    {_, _, v, at} = Enum.max_by(l, &elem(&1, 2))
    c = chains[cid]
    head = List.last(c)
    cur = length(c)
    d = if is_map(head["detail"]), do: head["detail"], else: %{}

    %{
      from: from,
      to: head["node"],
      claim_id: cid,
      claim_v: v,
      cur_v: cur,
      kind: if(cur > v, do: d["version_kind"] || "revised"),
      reason: if(cur > v, do: one(d["reason"])),
      title: title(head),
      head: head["id"],
      at: at
    }
  end

  @doc "A stale use's one line: \"uses v1 of <title>, now narrowed: <reason>\"."
  def stale_line(l),
    do: "uses v#{l.claim_v} of #{l.title}, now v#{l.cur_v} #{l.kind}" <> if(l.reason, do: ": #{l.reason}", else: "")

  def stale?(l), do: l.cur_v > l.claim_v

  # heads: results nobody supersedes
  defp heads(results) do
    under = MapSet.new(results, & &1["supersedes"])
    Enum.reject(results, &MapSet.member?(under, &1["id"]))
  end

  # oldest first, ending at the head
  defp chain(by, h) do
    Stream.unfold({h, MapSet.new()}, fn
      {nil, _} ->
        nil

      {x, seen} ->
        if MapSet.member?(seen, x["id"]), do: nil, else: {x, {by[x["supersedes"]], MapSet.put(seen, x["id"])}}
    end)
    |> Enum.reverse()
  end

  defp title(r) do
    d = if is_map(r["detail"]), do: r["detail"], else: %{}
    one(d["title"]) || one(r["claim"]) || r["id"]
  end

  defp tokens(t), do: ~r/[A-Za-z0-9_\-]{8,}/ |> Regex.scan(t) |> List.flatten() |> Enum.uniq()

  defp text(m), do: inspect(m, limit: :infinity, printable_limit: :infinity)

  defp one(s) when is_binary(s),
    do:
      (case String.trim(s) |> String.split("\n", parts: 2) do
         ["" | _] -> nil
         [l | _] -> l
       end)

  defp one(_), do: nil
end
