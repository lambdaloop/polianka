defmodule PoliankaWeb.ReportLive.Model.Feed do
  @moduledoc """
  Feed items, claims, results and figures of the report page model.
  """
  alias PoliankaWeb.ReportLive.Model.Util

  @conf %{"low" => "low", "med" => "medium", "high" => "high"}
  @raster ~w(.png .jpg .jpeg .gif .webp .bmp .avif)
  @fig_kinds ~w(image plot figure)
  @update_re ~r/^\W*(deployed|deploy(ing)?\b|hot[- ]?reload(ed|ing)?|restart(ed|ing)?|ready to hot-reload)/i
  @outline_re ~r/^(.*?)\s*([✓✗])\s*(.*?)\s*\((\d+s)\)$/u

  def result(r, post_by, att_by) do
    p = post_by[r["post"]]
    a = Map.get(att_by, r["post"], [])
    st = r["status"]
    word = if st in ["rejected", "superseded"], do: st, else: "accepted"

    Map.merge(r, %{
      "word" => word,
      "post_text" => String.trim((p && p["text"]) || ""),
      "attachments" => a,
      "figs" => Enum.filter(a, &fig_kind/1)
    })
  end

  @doc """
  The answer line of a session with no living report: the key claim, else the newest
  claim, else the newest report that states an outcome. Never a waiting or blocked reason.
  """
  def fallback_answer(results, reported) do
    r = Enum.find(results, &(&1["key"] in [true, 1])) || List.first(results)
    rep = Enum.find(reported, &(&1.reason in ["done", "finished", "complete", "result"]))

    cond do
      r -> plain_title(r["claim"])
      rep -> rep.takeaway |> String.split("\n") |> hd()
      true -> nil
    end
  end

  @doc """
  A claim title of one or two plain sentences: no "vN" tag and no trailing run of numbers;
  the full text stays in the popup.
  """
  def plain_title(nil), do: nil

  def plain_title(c) do
    t = c |> to_string() |> String.split("\n") |> hd()
    t = Regex.replace(~r/^\s*v\d{1,2}\b\s*[:·—–-]?\s*/iu, t, "")
    t = Regex.replace(~r/\s*\(v\d{1,2}\)\s*$/iu, t, "")

    first =
      case Regex.run(~r/^(.{20,}?[.!?;])(\s|$)/u, t) do
        [_, s, _] -> s
        _ -> t
      end

    first = first |> String.trim_trailing(";") |> String.trim()

    if String.length(first) > 150 do
      cut = first |> String.slice(0, 150) |> String.replace(~r/\s+\S*$/u, "")
      cut <> "…"
    else
      first
    end
  end

  @doc """
  The claim view of a result head (spec 1.3): title, detail fields and the version
  list oldest first. Legacy supersede chains read as kind revised, reason "migrated".
  """
  def claim_of(r) do
    d = if is_map(r["detail"]), do: Polianka.ContextRef.strip_deep(r["detail"]), else: %{}
    chain = Enum.reverse([r | r["older"] || []])

    versions = versions(chain)
    list = fn k -> d[k] |> List.wrap() |> Enum.filter(&(is_binary(&1) and String.trim(&1) != "")) end
    out? = d["state"] == "ruled_out"

    full = Util.one(r["claim"])
    title = Util.one(d["title"]) || plain_title(full)

    %{
      title: title,
      summary: d["summary"] || if(full && title != full, do: full),
      full: full,
      method: d["method"],
      limitations: list.("limitations"),
      ruled_out: list.("ruled_out"),
      label: d["label"],
      state: if(out?, do: "ruled_out", else: "current"),
      reason: if(out?, do: d["reason"]),
      v: length(chain),
      versions: versions,
      picked: picked_v(r)
    }
  end

  # The claim of a chat row at the version it was posted: an earlier version carries its head's versions,
  # count and pick, and `posted` (its own number); the head is posted at its latest version.
  defp posted_claim(%{"head_row" => head, "posted_v" => v} = r) do
    h = claim_of(head)
    r |> claim_of() |> Map.merge(%{v: h.v, versions: h.versions, picked: h.picked, posted: v})
  end

  defp posted_claim(r) do
    c = claim_of(r)
    Map.put(c, :posted, c.v)
  end

  defp versions(chain) do
    for {x, v} <- Enum.with_index(chain, 1) do
      xd = if is_map(x["detail"]), do: Polianka.ContextRef.strip_deep(x["detail"]), else: %{}
      kind = if v > 1, do: xd["version_kind"] || "revised"
      reason = if v > 1, do: xd["reason"] || "migrated"
      %{id: x["id"], v: v, at: x["created_at"], kind: kind, reason: reason, claim: Util.one(x["claim"])}
    end
  end

  defp picked_v(%{"picked" => %{"v" => v}}) when is_integer(v), do: v
  defp picked_v(_), do: nil

  def heads(results) do
    results = infer_chains(results)
    by_id = Map.new(results, &{&1["id"], &1})

    chain = fn r ->
      Stream.unfold({r["supersedes"], MapSet.new()}, fn {cur, seen} ->
        if Map.has_key?(by_id, cur) and not MapSet.member?(seen, cur),
          do: {by_id[cur], {by_id[cur]["supersedes"], MapSet.put(seen, cur)}},
          else: nil
      end)
      |> Enum.to_list()
    end

    under = results |> Enum.flat_map(chain) |> MapSet.new(& &1["id"])
    for r <- results, not MapSet.member?(under, r["id"]), do: Map.put(r, "older", chain.(r))
  end

  @doc """
  Read-time migration for old sessions: a result whose claim starts with `vN`
  (N >= 2) and names no earlier version is linked to the latest earlier result
  of the same session and series that starts with `v(N-1)` (no such result: it
  starts its own claim, so a "v2" never swallows an unrelated earlier finding),
  as a `revised` version with reason "migrated (vN in text)". Nothing is written.
  """
  def infer_chains(results) do
    sorted = Enum.sort_by(results, &to_string(&1["created_at"]))

    {out, _} =
      Enum.map_reduce(sorted, [], fn r, prev ->
        n = vnum(r["claim"])
        linked? = r["supersedes"] not in [nil, ""] or r["claim_id"] not in [nil, "", r["id"]]
        same = Enum.filter(prev, &(&1["node"] == r["node"] and &1["series"] == r["series"]))

        p = if n && n >= 2 && not linked?, do: Enum.find(same, &(vnum(&1["claim"]) == n - 1))

        r =
          if p do
            d = if is_map(r["detail"]), do: Polianka.ContextRef.strip_deep(r["detail"]), else: %{}

            r
            |> Map.put("supersedes", p["id"])
            |> Map.put("detail", Map.merge(%{"version_kind" => "revised", "reason" => "migrated (v#{n} in text)"}, d))
          else
            r
          end

        {r, [r | prev]}
      end)

    order = Map.new(Enum.with_index(results), fn {r, i} -> {r["id"], i} end)
    Enum.sort_by(out, &order[&1["id"]])
  end

  defp vnum(c) when is_binary(c) do
    case Regex.run(~r/^\s*v(\d{1,2})\b/i, c) do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  defp vnum(_), do: nil

  def bare(nil), do: nil
  def bare(sha), do: sha |> to_string() |> String.replace_prefix("sha256:", "")

  def fig_kind(a) do
    blob = a["blob"]
    mime = String.downcase(a["mime"] || "")
    meta = if is_map(a["meta"]), do: a["meta"], else: %{}

    cond do
      !blob ->
        nil

      mime != "" and String.starts_with?(mime, "video/") ->
        "video"

      mime != "" ->
        if String.starts_with?(mime, "image/") and mime != "image/svg+xml", do: "image"

      a["kind"] == "video" ->
        "video"

      true ->
        name = String.downcase(meta["name"] || a["name"] || a["local_path"] || "")
        if a["kind"] in @fig_kinds and (name == "" or String.ends_with?(name, @raster)), do: "image"
    end
  end

  defp parts(atts) do
    Enum.reduce(atts, {[], [], 0, []}, fn a, {f, t, o, d} ->
      cond do
        tv = PoliankaWeb.Ptable.attachment_view(a) -> {f, t ++ [tv], o, d}
        k = fig_kind(a) -> {f ++ [Map.merge(a, %{"blob" => bare(a["blob"]), "fig" => k})], t, o, d}
        true -> {f, t, o + if(a["kind"] != "markdown", do: 1, else: 0), d ++ [a]}
      end
    end)
  end

  # the node a post or result belongs to, so its blob-less file attachments can be opened from it
  defp with_node(atts, nid), do: Enum.map(atts || [], &Map.put_new(&1, "node", nid))

  @doc "Result metrics `%{name => %{value, better?} | number}` as display chips, in name order."
  def metrics(m) when is_map(m) and map_size(m) > 0 do
    for {k, v} <- Enum.sort_by(m, &to_string(elem(&1, 0))), {val, better} = metric_val(v), val != nil do
      %{
        name: String.replace(to_string(k), "_", " "),
        text: PoliankaWeb.Ptable.fmt_cell(val, nil),
        arrow: %{"higher" => "↑", "lower" => "↓"}[better]
      }
    end
  end

  def metrics(_), do: []

  defp metric_val(%{} = v), do: {v["value"], v["better"]}
  defp metric_val(v) when is_number(v) or is_binary(v), do: {v, nil}
  defp metric_val(_), do: {nil, nil}

  def thumb(figs) do
    case Enum.find(figs, &(&1["fig"] == "image")) do
      %{"blob" => b} = a ->
        %{
          src: "/blob/#{b}/d/thumb480",
          full: "/blob/#{b}",
          view: "/blob/#{b}/d/view1600",
          caption: a["caption"] || "",
          video: false
        }

      nil ->
        case Enum.find(figs, &(&1["fig"] == "video" and &1["preview_blob"])) do
          nil ->
            nil

          a ->
            %{
              src: "/blob/#{bare(a["preview_blob"])}/d/thumb480",
              full: "/blob/#{a["blob"]}",
              view: nil,
              caption: a["caption"] || "",
              video: true
            }
        end
    end
  end

  def fig_block(b) do
    sha = bare(b["blob"])
    kind = if sha, do: fig_kind(%{"blob" => sha, "kind" => "image", "name" => b["attachment"]})

    %{
      id: b["id"],
      blob: if(kind == "image", do: sha),
      file: if(sha && is_nil(kind), do: sha),
      attachment: b["attachment"],
      caption: Util.one(b["caption"]),
      made_by: Util.one(b["made_by"]),
      sha: sha
    }
  end

  def derive_figs(allres, posts) do
    rank = fn r -> if r["key"] in [true, 1] and r["status"] != "rejected", do: 0, else: 1 end

    srcs =
      Enum.map(Enum.sort_by(allres, rank), &{"res", &1["id"], &1["claim"], &1["figs"]}) ++
        Enum.map(
          Enum.sort_by(posts, &if(&1["level"] in ~w(plan scope_change), do: 0, else: 1)),
          &{"post", &1["id"], &1["takeaway"], &1["figs"]}
        )

    {figs, _} =
      Enum.reduce(srcs, {[], MapSet.new()}, fn {_k, _id, cap, fs}, acc ->
        Enum.reduce(fs, acc, fn a, {l, seen} ->
          b = bare(a["blob"])

          if fig_kind(a) != "image" or MapSet.member?(seen, b),
            do: {l, seen},
            else:
              {l ++
                 [
                   %{
                     blob: b,
                     sha: b,
                     file: nil,
                     attachment: nil,
                     caption: Util.one(a["caption"]) || Util.one(cap),
                     made_by: nil
                   }
                 ], MapSet.put(seen, b)}
        end)
      end)

    figs
  end

  @doc """
  Cards for a chat, as feed items with `node` set. The topic manager chat (default): sessions'
  posts with an attachment (claims) and key results (head of each supersede chain); posts without evidence are notes (old milestones too) and show only with `notes: true`.
  `only: nid` (a session's own page): every post and result of that session.
  `all: true`: every result head of the topic (the Overview claims table).
  """
  def chat_items(posts_all, results_all, atts, opts \\ []) do
    only = opts[:only] && to_string(opts[:only])
    posts_all = Enum.filter(posts_all, &mine?(&1, only))
    results_all = Enum.filter(results_all, &mine?(&1, only))
    att_by = atts_by_post(atts)
    post_by = Map.new(posts_all, &{&1["id"], &1})
    allres = Enum.map(results_all, &result(&1, post_by, att_by))
    res_posts = MapSet.new(allres, & &1["post"])
    node = Map.new(posts_all ++ results_all, &{&1["id"], &1["node"]})
    ps = chat_posts(posts_all, res_posts, att_by, only, opts)
    rs = chat_results(allres, only, opts)
    for it <- feed_items(ps, rs), do: decorate(it, node)
  end

  defp decorate(it, node), do: it |> Map.put(:node, node[it.id]) |> then(&Map.put(&1, :upd, update_row(&1)))

  defp mine?(r, only), do: only == nil or to_string(r["node"] || "") == only

  defp atts_by_post(atts) do
    atts |> Enum.filter(&is_map/1) |> Enum.sort_by(&(&1["idx"] || 0)) |> Enum.group_by(& &1["post"])
  end

  defp chat_results(allres, only, opts) do
    for r <- heads(allres),
        r["status"] not in ["superseded", "rejected"],
        only != nil or opts[:all] == true or r["key"] in [true, 1],
        row <- if(opts[:versions] == true, do: posted_versions(r), else: [r]),
        do: row
  end

  # A chat keeps each version of a claim where it was posted: the earlier versions of a head join the
  # chat as their own rows, each knowing the head (for the newer versions) and its own number.
  defp posted_versions(%{"older" => [_ | _] = older} = head) do
    chain = Enum.reverse(older)

    earlier =
      for {o, i} <- Enum.with_index(chain, 1) do
        Map.merge(o, %{"older" => chain |> Enum.take(i - 1) |> Enum.reverse(), "head_row" => head, "posted_v" => i})
      end

    earlier ++ [head]
  end

  defp posted_versions(head), do: [head]

  defp chat_posts(posts_all, res_posts, att_by, only, opts) do
    for p <- posts_all,
        only != nil or opts[:notes] == true or Map.get(att_by, p["id"], []) != [],
        not MapSet.member?(res_posts, p["id"]) do
      post_row(p, Map.get(att_by, p["id"], []))
    end
  end

  defp post_row(p, a) do
    %{
      "id" => p["id"],
      "node" => p["node"],
      "takeaway" => Util.one(p["takeaway"]),
      "text" => String.trim(p["text"] || ""),
      "level" => p["level"],
      "created_at" => p["created_at"],
      "attachments" => a
    }
  end

  def feed_items(posts, results) do
    ps = for p <- posts, do: post_item(p)
    rs = for r <- results, do: result_item(r)

    (ps ++ rs)
    |> Enum.sort_by(&{&1.at, &1.id}, :desc)
    |> Enum.map(fn it ->
      vids = Enum.filter(it.figures, &(&1["fig"] == "video"))
      Map.merge(it, %{vids: vids, imgs: it.figures -- vids, thumb: thumb(it.figures), new: false, deployed: nil})
    end)
  end

  defp post_item(p) do
    {f, t, o, d} = parts(with_node(p["attachments"], p["node"]))

    %{
      id: p["id"],
      kind: "post",
      level: p["level"],
      key: false,
      at: p["created_at"] || "",
      takeaway: p["takeaway"],
      text: p["text"],
      figures: f,
      tables: t,
      files: o,
      docs: d,
      status: nil,
      older_items: [],
      supersedes: 0,
      metrics: [],
      confidence: nil
    }
  end

  @rev_label %{
    "revised" => "Revises",
    "superseded" => "Supersedes",
    "narrowed" => "Narrows",
    "retracted" => "Retracts",
    "contested" => "Contests"
  }

  # The version this one revises: its direct predecessor (older is newest first), with this version's kind and reason.
  defp revision_of(r) do
    case r["older"] do
      [prev | _] ->
        d = if is_map(r["detail"]), do: Polianka.ContextRef.strip_deep(r["detail"]), else: %{}
        kind = d["version_kind"] || "revised"

        %{
          kind: kind,
          label: Map.get(@rev_label, kind, "Revises"),
          claim: Util.one(prev["claim"]),
          reason: Util.one(d["reason"])
        }

      _ ->
        nil
    end
  end

  defp result_item(r) do
    {f, t, o, d} = parts(with_node(r["attachments"], r["node"]))
    key = r["key"] in [true, 1] and r["status"] != "rejected"

    %{
      id: r["id"],
      kind: "result",
      level: if(key, do: "key", else: "result"),
      key: key,
      at: r["created_at"] || "",
      takeaway: Util.one(r["claim"]),
      text: r["post_text"],
      figures: f,
      tables: t,
      files: o,
      docs: d,
      status: r["word"],
      metrics: metrics(r["metrics"]),
      confidence: @conf[r["confidence"]],
      supersedes: length(r["older"]),
      older_items: Enum.map(r["older"], &%{id: &1["id"], claim: Util.one(&1["claim"]), status: &1["word"]}),
      cl: posted_claim(r),
      revision: revision_of(r)
    }
  end

  @doc """
  Claims-only mapping at render time (no writes). Returns {claims, notes, rest}:
  a result or post with a figure, video, table or attachment is a claim; one without is a note (a muted
  line); a deploy / hot-reload / restart notice is an update note; a plan post is a note; a rejected result
  is a retracted (ruled-out) claim. Report cards stay in `rest`. Answer claims (cited by the report's
  `answer`, else its pins, else the key results) are the big ones; nothing else ranks claims.
  """
  def classify(items, ans_ids) do
    ans = MapSet.new(ans_ids)

    {cls, notes, rest} =
      Enum.reduce(items, {[], [], []}, fn it, {c, n, r} ->
        cond do
          it.kind not in ["result", "post"] -> {c, n, [it | r]}
          it.kind == "post" and update_post?(it) -> {c, [note(it, "update") | n], r}
          it.kind == "post" and it.level == "plan" -> {c, [note(it, "note") | n], r}
          evidence?(it) or MapSet.member?(ans, it.id) -> {[as_claim(it, MapSet.member?(ans, it.id)) | c], n, r}
          true -> {c, [note(it, "note") | n], r}
        end
      end)

    {Enum.reverse(cls), Enum.reverse(notes), Enum.reverse(rest)}
  end

  def evidence?(it), do: Enum.any?([it[:figures], it[:tables], it[:files], it[:docs]], &(&1 not in [nil, [], 0]))

  # a hub action line ("deploy 3a6c597 ✓ healthy (42s)") is an update too, not a claim
  def update_post?(it),
    do: is_binary(it.takeaway) and (Regex.match?(@update_re, it.takeaway) or Regex.match?(@outline_re, it.takeaway))

  @doc """
  The one-line form of an update post (hub-written deploy / hot-reload / restart): `%{text, bad, n, kind}`, or nil.
  "deploy 3a6c597 ✓ healthy (42s)" reads "deploy 3a6c597 · healthy · 42s"; a ✗ or failure is `bad` (amber).
  """
  def update_row(%{kind: "post", takeaway: t} = it) when is_binary(t) do
    if update_post?(it) do
      kind = t |> String.downcase() |> String.replace(~r/[^a-z ]/u, "") |> String.split() |> List.first() |> to_string()

      case Regex.run(@outline_re, t) do
        [_, title, mark, state, secs] ->
          %{
            text: Enum.join(Enum.reject([String.trim(title), state, secs], &(&1 == "")), " · "),
            bad: mark == "✗",
            n: 1,
            kind: kind
          }

        _ ->
          %{text: t, bad: Regex.match?(~r/✗|fail|rolled back/i, t), n: 1, kind: kind}
      end
    end
  end

  def update_row(_), do: nil

  defp note(it, kind),
    do: %{id: it.id, at: it.at, text: it.takeaway || Util.one(it[:text]) || "", kind: kind, from: it.kind}

  defp as_claim(it, answer?) do
    cl =
      if it.kind == "result" do
        c = it.cl

        if it.status in ["rejected", "retracted"],
          do: %{c | state: "ruled_out", reason: c.reason || "retracted"},
          else: c
      else
        full = Util.one(it.takeaway)
        title = plain_title(full) || full || ""
        body = Util.one(it.text)

        %{
          title: title,
          summary: if(full && full != title, do: full) || body,
          full: full,
          method: nil,
          limitations: [],
          ruled_out: [],
          label: nil,
          state: "current",
          reason: nil,
          v: 1,
          versions: [],
          from_post: true
        }
      end

    %{it | key: answer?} |> Map.put(:cl, cl)
  end

  @doc "Claim ids the answer line cites: report `answer` ids, else pinned results/posts, else key results."
  def answer_ids(doc, items) do
    have = MapSet.new(items, & &1.id)
    pick = fn l -> l |> List.wrap() |> Enum.filter(&(is_binary(&1) and MapSet.member?(have, &1))) end

    cond do
      (a = pick.(doc["answer"])) != [] -> a
      (p = pick.(doc["pin"])) != [] -> p
      true -> items |> Enum.filter(&(&1.kind == "result" and &1.key)) |> Enum.map(& &1.id)
    end
  end

  @doc "When the report has no written result line: the cited claims' titles."
  def answer_text(ids, claims) do
    t = for id <- ids, c = Enum.find(claims, &(&1.id == id)), do: c.cl.title
    if t != [], do: Enum.join(t, " · ")
  end

  def pinned_ids(items, doc) do
    have = MapSet.new(items, & &1.id)

    pin =
      (doc["pin"] || []) |> List.wrap() |> Enum.filter(&(is_binary(&1) and MapSet.member?(have, &1))) |> Enum.take(3)

    if pin != [],
      do: pin,
      else: items |> Enum.filter(&(&1.kind == "result" and &1.key)) |> Enum.map(& &1.id) |> Enum.take(3)
  end

  def claim(b, res_by) do
    lab = b["label"] || "observed"
    rid = b["result"]

    rs =
      cond do
        !rid -> nil
        r = res_by[rid] -> %{id: rid, status: r["status"], word: r["word"]}
        true -> %{id: rid, status: "unknown", word: "result not on the hub yet"}
      end

    %{
      id: b["id"],
      text: Util.one(b["text"]),
      label: lab,
      mark: if(lab in ~w(inferred speculative), do: lab),
      confidence: @conf[b["confidence"]],
      evidence: Enum.filter(b["evidence"] || [], &is_map/1),
      result: rs
    }
  end
end
