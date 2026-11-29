defmodule Polianka.Root.Ledger do
  @moduledoc """
  Ledger folding and the budgeted ledger card (port of ext/src/ledger/ledger.ts: foldLines, effective, line, card). Pure.

  Lines and folded entries are string-keyed maps (as read from ledger.jsonl). A fold is
  `%{order: [id], entries: %{id => entry}}`: `order` keeps first-insertion order like a JS Map.
  """
  @behaviour Polianka.LedgerStore
  alias Polianka.Root.{PromptKinds, Text}

  @human_via MapSet.new(~w(result_accept spec_approval grant_op write_paths_answer))
  @policy_rank ~w(NEVER DENY ASK WARN PREFER GRANT POLICY)

  def human_owned?(e) do
    get_in(e, ["source", "by"]) == "human" or by(e)["kind"] == "human" or MapSet.member?(@human_via, by(e)["via"])
  end

  defp by(e), do: (is_map(e["by"]) && e["by"]) || %{}

  @doc "Fold ledger lines (file order) into current entry states."
  def fold_lines(lines) do
    Enum.reduce(lines, %{order: [], entries: %{}}, fn
      %{"kind" => "entry", "id" => id} = l, acc when is_binary(id) and id != "" ->
        fold_entry(acc, l, id)

      %{"kind" => "status", "target" => tid} = l, acc when is_binary(tid) and tid != "" ->
        fold_status(acc, l, tid)

      _, acc ->
        acc
    end)
  end

  defp fold_entry(acc, l, id) do
    e =
      Map.merge(l, %{
        "level" => "topic",
        "status" => l["status"] || "active",
        "pinned" => truthy(l["pinned"]),
        "human_owned" =>
          if(Map.has_key?(l, "human_owned") and l["human_owned"] != nil,
            do: l["human_owned"],
            else: human_owned?(l)
          ),
        "superseded_by" => nil,
        "history" => []
      })

    order = if Map.has_key?(acc.entries, id), do: acc.order, else: acc.order ++ [id]
    acc = %{acc | order: order, entries: Map.put(acc.entries, id, e)}
    if e["status"] == "active", do: supersede(acc, e), else: acc
  end

  defp fold_status(acc, l, tid) do
    case acc.entries[tid] do
      nil ->
        acc

      t ->
        t = %{
          t
          | "history" => t["history"] ++ [%{"op" => l["op"], "ts" => l["ts"], "by" => l["by"], "note" => l["note"]}]
        }

        {t, after_fun} = status_op(t, l)
        acc = put(acc, t)
        if after_fun, do: supersede(acc, t), else: acc
    end
  end

  defp status_op(t, l) do
    st = t["status"]

    case l["op"] do
      "revert" ->
        {%{t | "status" => "reverted"}, false}

      "expire" ->
        {if(st == "active", do: %{t | "status" => "expired"}, else: t), false}

      "reject" ->
        {if(st == "proposed", do: %{t | "status" => "rejected"}, else: t), false}

      "confirm" ->
        confirm_status(t, l)

      "pin" ->
        {%{t | "pinned" => true}, false}

      "unpin" ->
        {%{t | "pinned" => false}, false}

      "review" ->
        {Map.put(t, "fields", Map.put(t["fields"] || %{}, "review_status", get_in(l, ["data", "review_status"]))),
         false}

      "use" ->
        use_status(t, l)

      _ ->
        {t, false}
    end
  end

  defp confirm_status(t, l) do
    st = t["status"]

    cond do
      st == "proposed" ->
        t = %{t | "status" => "active"}
        t = if get_in(l, ["by", "kind"]) == "human", do: %{t | "human_owned" => true}, else: t
        {t, true}

      t["type"] == "assumption" and st == "active" ->
        {%{t | "status" => "resolved"}, false}

      true ->
        {t, false}
    end
  end

  defp use_status(t, l) do
    rem = get_in(l, ["data", "remaining"])

    if t["fields"] && is_number(rem),
      do: {Map.put(t, "fields", Map.put(t["fields"], "uses_left", rem)), false},
      else: {t, false}
  end

  defp supersede(acc, e) do
    with sid when is_binary(sid) <- e["supersedes"],
         %{} = t <- acc.entries[sid],
         true <- t["status"] in ["active", "proposed"] do
      st = if t["type"] == "question" and e["type"] != "question", do: "resolved", else: "superseded"
      put(acc, %{t | "status" => st, "superseded_by" => e["id"]})
    else
      _ -> acc
    end
  end

  defp put(acc, e), do: %{acc | entries: Map.put(acc.entries, e["id"], e)}

  def entries(fold), do: Enum.map(fold.order, &fold.entries[&1])

  @doc "Token estimate: ceil(js_length / 3.6)."
  def tok(s), do: ceil_div(Text.js_length(s), 3.6)
  defp ceil_div(n, d), do: trunc(Float.ceil(n / d))

  def policy_prefix(e) do
    f = e["fields"] || %{}

    cond do
      f["role"] == "write_root" -> "WRITE"
      f["role"] == "grant" -> "GRANT[#{f["d12_class"] || "?"}]"
      f["effect"] == "deny" -> if truthy(f["sticky"]), do: "NEVER", else: "DENY"
      f["effect"] == "require_ask" -> "ASK"
      f["effect"] == "warn" -> "WARN"
      f["effect"] == "prefer" -> "PREFER"
      f["effect"] == "allow" -> "GRANT"
      true -> "POLICY"
    end
  end

  def policy_rank(e) do
    p = policy_prefix(e)
    grant? = String.starts_with?(p, "GRANT[")
    key = if grant? or p == "WRITE", do: "GRANT", else: p
    idx = Enum.find_index(@policy_rank, &(&1 == key)) || -1

    idx +
      cond do
        grant? -> 0.5
        p == "WRITE" -> 0.7
        true -> 0
      end
  end

  @doc "E(N): effective entries for a node (`%{id, ancestors, mode, is_root}`)."
  def effective(fold, n, statuses \\ ["active"]) do
    fold
    |> entries()
    |> Enum.filter(&(&1["status"] in statuses and in_scope?(&1["scope"] || %{}, n)))
  end

  # an entry's scope narrows by node (and its ancestors), by the node's kind (legacy modes), Pace and Access;
  # an empty axis, or a node that does not state that setting, does not narrow
  defp in_scope?(sc, n) do
    ns = n[:settings] || %{}

    node_in?(sc["nodes"] || [], n) and mode_in?(sc["modes"] || [], n) and
      setting_in?(List.wrap(sc["pace"]), ns["pace"], &(&1 == &2)) and
      setting_in?(List.wrap(sc["access"]), ns["access"], fn want, have -> want in have end)
  end

  defp node_in?([], _n), do: true
  defp node_in?(nodes, n), do: Enum.any?(nodes, &(&1 == n.id or &1 in n.ancestors))

  defp mode_in?([], _n), do: true

  defp mode_in?(modes, n) do
    case n[:mode] do
      m when m in [nil, ""] -> true
      m -> Enum.any?(modes, &(PromptKinds.mode_or(&1) == PromptKinds.mode_or(m)))
    end
  end

  defp setting_in?([], _have, _match), do: true
  defp setting_in?(_want, have, _match) when have in [nil, "", []], do: true
  defp setting_in?(want, have, match), do: Enum.any?(want, &match.(&1, have))

  def line(e) do
    cond do
      e["type"] == "policy" ->
        f = e["fields"] || %{}

        t =
          if f["role"] == "write_root",
            do: "#{Enum.join(f["paths"] || [], ", ")} (#{f["scope"] || "topic"})",
            else: to_string(e["text"])

        t =
          if f["expires_at"] not in [nil, "", false],
            do: t <> " (until #{String.slice(to_string(f["expires_at"]), 0, 10)})",
            else: t

        "- #{policy_prefix(e)}: #{t} [#{e["id"]}]"

      e["type"] == "fact" and by(e)["via"] == "result_accept" ->
        "- Accepted: #{e["text"]} [#{e["id"]}]"

      true ->
        "- #{e["text"]} [#{e["id"]}]"
    end
  end

  @doc "Budgeted ledger card. `now_ms` replaces Date.now(). Returns %{text, hash, ids, omitted}."
  def card(fold, n, label, budget \\ 1500, now_ms, ctx \\ %{}) do
    eff = effective(fold, n) |> Enum.filter(&(&1["pinned"] and &1["type"] in ~w(policy agreement fact question)))
    main_q = Enum.find(eff, &(&1["type"] == "question" and truthy(get_in(&1, ["fields", "main"]))))
    policies = sorted_policies(eff)

    must_ids =
      (if(main_q, do: [main_q["id"]], else: []) ++
         (policies
          |> Enum.filter(&(policy_prefix(&1) in ~w(NEVER DENY ASK WRITE) or get_in(&1, ["fields", "role"]) == "grant"))
          |> Enum.map(& &1["id"])))
      |> Enum.uniq()

    rest = ranked_rest(eff, MapSet.new(must_ids), ctx, now_ms)
    {included, omitted} = fit_budget(fold, must_ids, rest, budget)
    lines = card_lines(eff, main_q, policies, MapSet.new(included))
    render_card(fold, n, label, budget, lines, included, omitted)
  end

  defp sorted_policies(eff) do
    eff
    |> Enum.filter(&(&1["type"] == "policy"))
    |> Enum.sort(fn a, b ->
      ra = policy_rank(a)
      rb = policy_rank(b)
      if ra != rb, do: ra < rb, else: ts(b) >= ts(a)
    end)
  end

  # the pinned entries that are not must-haves, best score first
  defp ranked_rest(eff, must, ctx, now_ms) do
    tags = ctx[:tags] || []
    thread = ctx[:thread]

    age = fn e ->
      case parse_ms(e["ts"]) do
        :nan -> 0
        t -> min(2, (now_ms - t) / 86_400_000 * 0.1)
      end
    end

    score = fn e ->
      if(e["human_owned"], do: 3, else: 0) +
        case e["type"] do
          "policy" -> 2
          "agreement" -> 1
          _ -> 0
        end +
        if(Enum.any?(e["tags"] || [], &(&1 in tags)), do: 1, else: 0) +
        if(thread && e["thread"] == thread, do: 1, else: 0) - age.(e)
    end

    eff
    |> Enum.reject(&MapSet.member?(must, &1["id"]))
    |> Enum.map(&{&1, score.(&1)})
    |> Enum.sort(fn {_, a}, {_, b} -> b <= a end)
    |> Enum.map(&elem(&1, 0))
  end

  defp fit_budget(fold, must_ids, rest, budget) do
    total0 = Enum.reduce(must_ids, 0, &(&2 + tok(line(fold.entries[&1]))))

    {included, _, omitted} =
      Enum.reduce(rest, {must_ids, total0, 0}, fn e, {inc, total, om} ->
        t = tok(line(e))
        if total + t <= budget, do: {inc ++ [e["id"]], total + t, om}, else: {inc, total, om + 1}
      end)

    {included, omitted}
  end

  defp card_lines(eff, main_q, policies, inc) do
    pick = fn es -> Enum.filter(es, &MapSet.member?(inc, &1["id"])) end
    order = fn es -> Enum.sort(es, &(ts(&2) <= ts(&1))) end
    agreements = order.(pick.(Enum.filter(eff, &(&1["type"] == "agreement"))))
    acc = fn e -> if by(e)["via"] == "result_accept", do: 1, else: 0 end
    facts = order.(pick.(Enum.filter(eff, &(&1["type"] == "fact")))) |> Enum.sort(&(acc.(&2) - acc.(&1) <= 0))

    pl = pick.(policies)

    if(main_q, do: ["Question: #{main_q["text"]} [#{main_q["id"]}]"], else: []) ++
      if(pl != [], do: ["Policies:" | Enum.map(pl, &line/1)], else: []) ++
      if(agreements != [], do: ["Agreements:" | Enum.map(agreements, &line/1)], else: []) ++
      if facts != [], do: ["Facts:" | Enum.map(facts, &line/1)], else: []
  end

  defp render_card(fold, n, label, budget, lines, included, omitted) do
    body = Enum.join(lines, "\n")
    codes = Regex.scan(~r/\b[A-Z][A-Za-z]{0,3}\d+[a-z]?\b/, body) |> Enum.map(&hd/1) |> MapSet.new()
    eff_all = effective(fold, n)

    gl =
      eff_all
      |> Enum.filter(&(&1["type"] == "glossary" and MapSet.member?(codes, get_in(&1, ["fields", "term"]))))
      |> Enum.map(&"#{&1["fields"]["term"]} = #{&1["fields"]["expansion"]}")

    all =
      lines ++
        if(gl != [], do: ["Glossary (codes used above): #{Enum.join(gl, "; ")}."], else: []) ++
        if omitted > 0, do: ["(+#{omitted} pinned entries omitted for budget: ledger_query({pinned:true}))"], else: []

    head = "## Ledger card — #{label} · #{length(eff_all)} entries · #{Text.thousands(tok(Enum.join(all, "\n")))} tok"

    text =
      if lines != [],
        do: Enum.join([head | all], "\n"),
        else: "#{head}\n(empty — record durable facts, agreements and dead ends with ledger_append)"

    ids = included |> Enum.uniq() |> Enum.sort()

    hash =
      :crypto.hash(:sha, Enum.map_join(ids, ",", &"#{&1}:#{fold.entries[&1]["status"]}") <> "|#{budget}|#{text}")
      |> Base.encode16(case: :lower)

    %{text: text, hash: hash, ids: ids, omitted: omitted}
  end

  defp ts(e), do: to_string(e["ts"] || "")
  defp truthy(v), do: v not in [nil, false, 0, ""]

  defp parse_ms(s) do
    case Text.parse_iso_ms(s) do
      nil -> :nan
      ms -> ms
    end
  end

  # ------------------------------------------------------------------ dedupe, high-water mark, refold (ledger.ts)

  defp norm_text(s),
    do:
      s
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9 ]+/, " ")
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

  defp trigrams(s) do
    t = " #{norm_text(s)} "
    n = String.length(t)
    if n < 3, do: MapSet.new(), else: MapSet.new(0..(n - 3), &String.slice(t, &1, 3))
  end

  @doc """
  Task-card slice (ledger.ts slice, 03 §4.4): dead ends and key/accepted results of the
  thread or tags, then entries whose text shares words (> 3 letters) with the task, then
  open (non-main) questions; budgeted in tokens. "" when nothing is relevant.
  """
  def slice(fold, n, task, tags \\ [], thread \\ nil, budget \\ 1000) do
    eff = effective(fold, n)
    f = &(&1["fields"] || %{})

    rel =
      Enum.filter(eff, fn e ->
        (e["type"] == "dead_end" or
           (e["type"] == "result" and (truthy(f.(e)["key"]) or f.(e)["review_status"] == "accepted"))) and
          ((thread != nil and e["thread"] == thread) or Enum.any?(e["tags"] || [], &(&1 in tags)))
      end)

    qs =
      Enum.filter(
        eff,
        &(&1["type"] == "question" and not truthy(f.(&1)["main"]) and (thread == nil or &1["thread"] == thread))
      )

    out = budgeted_lines(rel ++ word_matches(eff, rel, task) ++ qs, budget)
    if out == [], do: "", else: Enum.join(["Relevant notes:" | out], "\n")
  end

  # entries (not pinned, not already relevant) sharing words (> 3 letters) with the task, best first
  defp word_matches(eff, rel, task) do
    words = norm_text(task) |> String.split(" ") |> Enum.filter(&(String.length(&1) > 3)) |> MapSet.new()

    eff
    |> Enum.reject(&(truthy(&1["pinned"]) or &1 in rel))
    |> Enum.map(fn e -> {e, norm_text(e["text"]) |> String.split(" ") |> Enum.count(&MapSet.member?(words, &1))} end)
    |> Enum.filter(&(elem(&1, 1) > 0))
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.take(12)
    |> Enum.map(&elem(&1, 0))
  end

  defp budgeted_lines(entries, budget) do
    {out, _} =
      Enum.reduce_while(entries, {[], 0}, fn e, {out, total} ->
        l = "- #{e["type"]} #{e["text"]} [#{e["id"]}]"
        t = tok(l)

        cond do
          total + t > budget -> {:halt, {out, total}}
          l in out -> {:cont, {out, total + t}}
          true -> {:cont, {out ++ [l], total + t}}
        end
      end)

    out
  end

  @doc "Trigram Jaccard similarity of two texts (ledger.ts trigramJaccard)."
  def trigram_jaccard(a, b) do
    {x, y} = {trigrams(a), trigrams(b)}

    if MapSet.size(x) == 0 or MapSet.size(y) == 0,
      do: 0.0,
      else:
        (
          i = MapSet.size(MapSet.intersection(x, y))
          i / (MapSet.size(x) + MapSet.size(y) - i)
        )
  end

  @doc """
  ledger.ts append: the closest active entry of the same type. `{:duplicate, id}` (>= 0.8: the
  append is not written), `{:near, id, score}` (>= 0.6: a warning) or nil.
  """
  def duplicate_of(active, type, text) do
    best =
      active
      |> Enum.filter(&(&1["type"] == type and &1["status"] in [nil, "active"]))
      |> Enum.map(&{&1["id"], trigram_jaccard(&1["text"] || "", text)})
      |> Enum.max_by(&elem(&1, 1), fn -> nil end)

    case best do
      {id, sc} when sc >= 0.8 -> {:duplicate, id}
      {id, sc} when sc >= 0.6 -> {:near, id, sc}
      _ -> nil
    end
  end

  defp line_key(%{"kind" => "entry", "id" => id}), do: {:e, id}
  defp line_key(%{"kind" => "status"} = l), do: {:s, l["target"], l["op"], l["ts"]}
  defp line_key(l), do: {:x, l}

  @doc "Append `new` to `lines`, skipping lines already present (same entry id / same status target+op+ts)."
  def merge_lines(lines, new) do
    seen = MapSet.new(lines, &line_key/1)

    {add, _} =
      Enum.reduce(new, {[], seen}, fn l, {acc, seen} ->
        k = line_key(l)
        if MapSet.member?(seen, k), do: {acc, seen}, else: {[l | acc], MapSet.put(seen, k)}
      end)

    lines ++ Enum.reverse(add)
  end

  @doc "Highest minted topic entry number (ledger.ts hwm): `%{\"topic_n\" => n}`."
  def hwm(lines) do
    n =
      Enum.reduce(lines, 0, fn
        %{"kind" => "entry", "id" => "L-" <> _ = id}, m ->
          max(
            m,
            case Integer.parse(id |> String.split("-") |> List.last()) do
              {i, _} -> i
              _ -> 0
            end
          )

        _, m ->
          m
      end)

    %{"topic_n" => n}
  end

  @doc """
  Keep at most `cap` lines without losing entries' current state: past the cap the lines are
  refolded into one entry line per entry (its folded status), oldest settled entries dropped first.
  """
  def refold_lines(lines, cap \\ 500) do
    if length(lines) <= cap do
      lines
    else
      f = fold_lines(lines)

      folded =
        Enum.map(entries(f), fn e ->
          e |> Map.drop(["history", "level", "superseded_by"]) |> Map.put("kind", "entry")
        end)

      {live, settled} = Enum.split_with(folded, &(&1["status"] in ["active", "proposed"] or &1["pinned"]))
      # live entries are never dropped, even when they alone pass the cap: only settled ones make room
      room = max(cap - length(live), 0)
      keep = MapSet.new(live ++ Enum.take(Enum.reverse(settled), room), & &1["id"])
      Enum.filter(folded, &MapSet.member?(keep, &1["id"]))
    end
  end
end
