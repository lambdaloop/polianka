defmodule Polianka.Tools.Hub.Report do
  @moduledoc """
  report_update (TS ext/src/runtime/reports.ts `update`, `outline`, `diffLine`): validate ops, apply them to the
  report doc, cap the top-level blocks, and describe the revision. Every error is one line and nothing changes on error.
  """

  @kinds ~w(now text list figure table claim commits assumptions notdone decision link)
  @labels ~w(observed inferred speculative)
  @confidence ~w(low med high)
  @evidence ~w(output commit figure paper result history)
  @max_blocks 12
  @outline_chars 1600
  @foldable ~w(text list table link)
  @fields %{
    "now" => ~w(doing next done_when),
    "text" => ~w(title md),
    "list" => ~w(title items),
    "table" => ~w(title columns rows),
    "figure" => ~w(blob attachment caption made_by),
    "claim" => ~w(text label confidence evidence result),
    "commits" => ~w(items),
    "assumptions" => ~w(items),
    "notdone" => ~w(items),
    "decision" => ~w(ask title),
    "link" => ~w(title href)
  }
  @refused "report_update refused, nothing changed:\n"

  def max_blocks, do: @max_blocks

  @doc """
  Apply `args` to `doc` (nil: a fresh one for `sid`). `own` = %{posts: MapSet, results: MapSet} of the caller's ids.
  Returns `{:ok, %{doc, rev, ops, diff_line, changed_blocks, notes, changed?}}` or `{:error, text}`.
  """
  def update(doc, sid, args, own, ts, opts \\ []) do
    doc = (doc || new_doc(sid, args, ts)) |> Map.put_new("blocks", []) |> Map.put_new("folded", [])
    ops = update_ops(args, doc)

    if ops == [] and not Enum.any?(~w(result title subtitle pin answer), &Map.has_key?(args, &1)) do
      {:error, "report_update needs ops (set|add|remove|move), a markdown body, an answer (claim ids) or a result line"}
    else
      {ops, notes} = drop_restated(ops, doc, own)

      with {:ok, pin} <- pin(args, own, "pin"), {:ok, ans} <- pin(args, own, "answer") do
        if ops == [] and not Enum.any?(~w(result title subtitle), &Map.has_key?(args, &1)) and pin == :keep and
             ans == :keep do
          {:ok,
           %{
             doc: doc,
             rev: doc["rev"] || 0,
             ops: [],
             diff_line: "no change",
             changed_blocks: [],
             notes: notes,
             changed?: false
           }}
        else
          with {:ok, r} <- apply_all(doc, ops, args, pin, notes, ts, opts[:upload] || fn _ -> nil end) do
            {:ok, put_answer(r, ans) |> open_goals_note(args)}
          end
        end
      end
    end
  end

  defp new_doc(sid, args, ts) do
    %{
      "session" => sid,
      "rev" => 0,
      "variant" => "full",
      "title" => args["title"] || sid,
      "subtitle" => nil,
      "result" => nil,
      "blocks" => [],
      "folded" => [],
      "updated_at" => ts
    }
  end

  # the ops list plus the markdown body (an added text block) and the legacy top-level next
  defp update_ops(args, doc) do
    ops = if is_list(args["ops"]), do: args["ops"], else: []
    body = args["body"]

    ops =
      if is_binary(body) and String.trim(body) != "",
        do: ops ++ [%{"op" => "add", "kind" => "text", "md" => String.trim(body)}],
        else: ops

    # legacy top-level next: Now's next (only when the doc has a now block)
    if args["next"] != nil and Enum.any?(doc["blocks"], &(&1["id"] == "now")),
      do: [%{"op" => "set", "id" => "now", "next" => args["next"]} | ops],
      else: ops
  end

  # A result line is the session wrapping up: nothing else ever ticks its Done when list, so say which
  # items are still open and how to close them (the page shows "Done when · 0 of N" otherwise).
  defp open_goals_note(%{doc: doc, notes: notes} = r, args) do
    now = Enum.find(List.wrap(doc["blocks"]), &(&1["kind"] == "now"))

    open =
      if is_map(now) and is_list(now["done_when"]),
        do: now["done_when"] |> Enum.map(&goal_item/1) |> Enum.filter(&(&1["state"] == "open")),
        else: []

    if open != [] and ((is_binary(args["result"]) and String.trim(args["result"]) != "") or args["next"] == "manager") do
      names = open |> Enum.take(3) |> Enum.map_join("; ", &"\"#{trunc(&1["text"], 40)}\"")

      msg =
        "#{length(open)} done_when item#{if length(open) == 1, do: " is", else: "s are"} still open (#{names}): if met, close each with report_update ops [{op: set, id: now, done_when: [{text, need, state: done, evidence}]}] (evidence: a claim id for answer, a commit sha for land, a job or watch id for run) or drop it with a note"

      %{r | notes: List.wrap(notes) ++ [msg]}
    else
      r
    end
  end

  defp drop_restated(ops, doc, own) do
    Enum.reduce(Enum.reverse(ops), {[], []}, fn o, {keep, notes} ->
      kind = is_map(o) && (o["kind"] || kind_of(doc, o["id"]))

      if is_map(o) and o["op"] in ["add", "set"] and kind == "claim" and o["result"] != nil and
           MapSet.member?(own.results, to_string(o["result"])) do
        {keep,
         [
           "claim #{o["id"] || "(new)"} dropped: result #{o["result"]} is already on the page — pinned instead? (report_update pin: [\"#{o["result"]}\"])"
           | notes
         ]}
      else
        {[o | keep], notes}
      end
    end)
  end

  defp kind_of(_doc, nil), do: nil
  defp kind_of(doc, id), do: Enum.find_value(doc["blocks"], &(&1["id"] == id && &1["kind"]))

  # report_update answer: the claim ids the answer line cites (1-3); [] clears
  defp put_answer(r, :keep), do: r

  defp put_answer(%{doc: doc} = r, ans) do
    changed? = ans != List.wrap(doc["answer"])
    doc = if ans == [], do: Map.delete(doc, "answer"), else: Map.put(doc, "answer", ans)
    line = if changed?, do: if(ans == [], do: "answer cleared", else: "answer cites #{length(ans)}"), else: ""
    d = [r.diff_line, line] |> Enum.reject(&(&1 in ["", "no change"])) |> Enum.join(" · ")
    %{r | doc: doc, diff_line: if(d == "", do: "no change", else: d)}
  end

  defp pin(args, own, key) do
    case Map.fetch(args, key) do
      :error ->
        {:ok, :keep}

      {:ok, nil} ->
        {:ok, []}

      {:ok, l} when is_list(l) ->
        raw = l |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == ""))
        mine? = &(MapSet.member?(own.posts, &1) or MapSet.member?(own.results, &1))
        bad = Enum.reject(raw, &(mine?.(&1) or Regex.match?(~r/^[pr]_[0-9A-Za-z]+$/, &1)))
        unknown = Enum.reject(raw, mine?)

        cond do
          length(raw) > 3 ->
            {:error, @refused <> "#{key} names at most 3 posts or results"}

          bad != [] ->
            {:error, @refused <> "#{key}: #{Enum.join(bad, ", ")} is not one of your post or result ids"}

          unknown != [] and MapSet.size(own.posts) + MapSet.size(own.results) > 0 ->
            {:error, @refused <> "#{key}: #{Enum.join(unknown, ", ")} is not one of your posts or results"}

          true ->
            {:ok, Enum.uniq(raw)}
        end

      _ ->
        {:error, @refused <> "#{key} must be a list of 1–3 post or result ids ([] clears it)"}
    end
  end

  defp apply_all(doc, ops, args, pin, notes, ts, upload) do
    rev = (doc["rev"] || 0) + 1
    before = doc["blocks"]
    acc = %{blocks: before, folded: doc["folded"], errs: [], applied: []}

    acc =
      ops
      |> Enum.with_index(1)
      |> Enum.reduce(acc, fn {o, n}, acc -> op(o, n, rev, acc) end)

    errs =
      Enum.reduce(acc.blocks, acc.errs, fn b, e ->
        if b["rev"] == rev, do: complete(b, e, "block #{b["id"]}"), else: e
      end)

    {result, errs} = result_line(doc, args, acc, errs)
    {blocks, folded, errs} = fold(acc.blocks, acc.folded, rev, errs)

    if errs != [] do
      {:error, @refused <> Enum.join(Enum.uniq(errs), "\n")}
    else
      blocks = upload_figures(blocks, rev, upload)
      d = diff_line(before, blocks)
      line = change_line(d, result, doc, pin)
      merged = %{"rev" => rev, "blocks" => blocks, "folded" => folded, "result" => result, "updated_at" => ts}
      doc = doc |> Map.merge(merged) |> put_pin(pin) |> put_title(args)

      {:ok,
       %{
         doc: doc,
         rev: rev,
         ops: Enum.reverse(acc.applied),
         diff_line: line,
         changed_blocks: d.changed,
         notes: notes,
         changed?: true
       }}
    end
  end

  defp result_line(doc, args, acc, errs) do
    if Map.has_key?(args, "result") do
      r =
        case Polianka.Boundary.Ledger.parse_takeaway(args["result"]) do
          {:ok, ""} ->
            nil

          {:ok, s} ->
            s

          {:error, why} ->
            Polianka.Boundary.rejected(:ledger_takeaway, args["result"], why)
            nil
        end

      spec =
        r &&
          Enum.find(
            acc.blocks,
            &(&1["kind"] == "claim" and &1["label"] == "speculative" and String.trim(to_string(&1["text"])) == r)
          )

      {r,
       if(spec,
         do: errs ++ ["result: #{spec["id"]} is speculative; a speculative claim can't be the result line"],
         else: errs
       )}
    else
      {doc["result"], errs}
    end
  end

  # a new figure's attachment path is uploaded to a blob (TS reports.ts attachment → blob)
  defp upload_figures(blocks, rev, upload) do
    Enum.map(blocks, fn
      %{"kind" => "figure", "rev" => ^rev} = b ->
        case (blank?(b["blob"]) and b["attachment"]) && upload.(to_string(b["attachment"])) do
          h when is_binary(h) -> Map.put(b, "blob", h)
          _ -> b
        end

      b ->
        b
    end)
  end

  defp change_line(d, result, doc, pin) do
    pin_changed = pin != :keep and pin != (doc["pin"] || [])

    [
      if(d.line != "no change", do: d.line, else: ""),
      if(result != doc["result"], do: "result line changed", else: ""),
      if(pin_changed, do: if(pin != [], do: "pinned #{length(pin)}", else: "pins cleared"), else: "")
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" · ")
    |> then(&if(&1 == "", do: "no change", else: &1))
  end

  defp put_pin(doc, pin),
    do:
      (case pin do
         :keep -> doc
         [] -> Map.delete(doc, "pin")
         l -> Map.put(doc, "pin", l)
       end)

  defp put_title(doc, args) do
    t = args["title"]

    doc =
      if is_binary(t) and String.trim(t) != "",
        do: Map.put(doc, "title", String.slice(String.trim(t), 0, 200)),
        else: doc

    if Map.has_key?(args, "subtitle"),
      do:
        Map.put(
          doc,
          "subtitle",
          if(args["subtitle"] in [nil, ""],
            do: nil,
            else: String.slice(String.trim(to_string(args["subtitle"])), 0, 400)
          )
        ),
      else: doc
  end

  defp op(o, n, rev, acc) do
    o = if is_map(o), do: o, else: %{}
    where = "op #{n} (#{o["op"] || "?"}#{if o["id"], do: " #{o["id"]}"})"
    cur = o["id"] && Enum.find(acc.blocks, &(&1["id"] == o["id"]))
    err = fn m -> %{acc | errs: acc.errs ++ ["#{where}: #{m}"]} end

    case op_problem(o, cur) do
      nil -> op_apply(o, cur, rev, acc, where, err)
      m -> err.(m)
    end
  end

  defp op_apply(%{"op" => k} = o, cur, _rev, acc, _where, _err) when k in ~w(remove move), do: op_remove(o, cur, acc)
  defp op_apply(%{"op" => "set"} = o, cur, rev, acc, where, _err) when cur != nil, do: op_set(o, cur, rev, acc, where)

  defp op_apply(o, _cur, rev, acc, where, err) do
    case add_problem(o, acc) do
      nil -> op_add(o, rev, acc, where)
      m -> err.(m)
    end
  end

  # why an op cannot be applied to the block it names, nil when it can
  defp op_problem(o, cur) do
    kind = o["op"]

    cond do
      kind not in ~w(set add remove move) ->
        "op must be set, add, remove or move"

      kind in ~w(remove move) and cur == nil ->
        "no block #{o["id"] || "(id missing)"}"

      kind in ~w(remove move) and cur["id"] == "now" ->
        "now always stays first"

      kind == "set" and cur != nil and o["kind"] not in [nil, cur["kind"]] ->
        "#{cur["id"]} is a #{cur["kind"]}; remove it and add a #{o["kind"]}"

      true ->
        nil
    end
  end

  # why an add (or a set of an unknown block) cannot go ahead, nil when it can
  defp add_problem(o, acc), do: add_problem(o["kind"], o, acc)

  defp add_problem(kind, o, _acc) when kind in [nil, ""] do
    "#{if o["op"] == "set", do: "no block #{o["id"]}; to add one give its kind", else: "add needs a kind"} (#{Enum.join(@kinds -- ["now"], ", ")})"
  end

  defp add_problem("now", _o, _acc), do: "there is one now block; use set on id now"

  defp add_problem(_kind, %{"id" => id}, acc) when id != nil do
    if Enum.any?(acc.blocks ++ acc.folded, &(&1["id"] == stored_id(id))), do: "block #{id} exists; use set"
  end

  defp add_problem(_kind, _o, _acc), do: nil

  defp op_remove(o, cur, acc) do
    acc = %{
      acc
      | blocks: List.delete(acc.blocks, cur),
        applied: [%{"op" => o["op"], "id" => cur["id"]} | acc.applied]
    }

    if o["op"] == "move", do: place(acc, cur, Map.get(o, "after")), else: acc
  end

  defp op_set(o, cur, rev, acc, where) do
    {_, fields, errs} = norm(cur["kind"], o, acc.errs, where)
    b = cur |> Map.merge(fields) |> Map.put("rev", rev)
    acc = %{acc | errs: errs, applied: [%{"op" => "set", "id" => b["id"], "kind" => b["kind"]} | acc.applied]}

    if Map.has_key?(o, "after") and b["id"] != "now",
      do: place(%{acc | blocks: List.delete(acc.blocks, cur)}, b, o["after"]),
      else: %{acc | blocks: Enum.map(acc.blocks, &if(&1 == cur, do: b, else: &1))}
  end

  # the id a block is stored under: text, at most 40 chars
  defp stored_id(id), do: String.slice(to_string(id), 0, 40)

  defp op_add(o, rev, acc, where) do
    {kind, fields, errs} = norm(o["kind"], o, acc.errs, where)
    id = if o["id"], do: stored_id(o["id"]), else: next_id(acc, kind)
    b = Map.merge(%{"id" => id, "kind" => kind, "rev" => rev}, fields)

    place(
      %{acc | errs: errs, applied: [%{"op" => "add", "id" => id, "kind" => kind} | acc.applied]},
      b,
      Map.get(o, "after", :end)
    )
  end

  defp next_id(acc, kind) do
    Stream.iterate(1, &(&1 + 1))
    |> Enum.find_value(fn i ->
      id = "#{kind}-#{i}"
      if !Enum.any?(acc.blocks ++ acc.folded, &(&1["id"] == id)), do: id
    end)
  end

  defp place(acc, b, :end), do: %{acc | blocks: acc.blocks ++ [b]}

  defp place(acc, b, aft) do
    i = Enum.find_index(acc.blocks, &(&1["id"] == (aft || "now")))

    cond do
      aft != nil and i == nil ->
        %{acc | errs: acc.errs ++ ["#{b["id"]}: after \"#{aft}\" is not a block"], blocks: acc.blocks ++ [b]}

      i == nil ->
        %{acc | blocks: [b | acc.blocks]}

      true ->
        %{acc | blocks: List.insert_at(acc.blocks, i + 1, b)}
    end
  end

  defp norm(kind, f, errs, _where) when kind not in @kinds do
    rest = Map.drop(f, ~w(op id kind after))

    md =
      cond do
        is_binary(rest["md"]) -> rest["md"]
        is_binary(rest["text"]) -> rest["text"]
        true -> JSON.encode!(rest)
      end

    {"text", %{"title" => rest["title"] || to_string(kind), "md" => md}, errs}
  end

  defp norm(kind, f, errs, where) do
    fields = Map.take(f, @fields[kind])
    e = fn errs, m -> errs ++ ["#{where}: #{m}"] end

    errs = if kind == "claim", do: claim_errs(fields, errs, where), else: errs

    {fields, errs} = done_when_fields(kind, fields, errs, e)

    errs =
      if Map.has_key?(fields, "items") and not is_list(fields["items"]),
        do: e.(errs, "items must be a list"),
        else: errs

    {kind, fields, errs}
  end

  defp done_when_fields(kind, fields, errs, e) do
    case {kind, Map.fetch(fields, "done_when")} do
      {"now", {:ok, l}} when is_list(l) ->
        items = Enum.map(l, &goal_item/1)

        {Map.put(fields, "done_when", items),
         Enum.reduce(items, errs, fn i, acc -> add_if(acc, goal_error(i), goal_error(i)) end)}

      {"now", {:ok, _}} ->
        {fields, e.(errs, "done_when must be a list of items {text, need, state, note, evidence}")}

      _ ->
        {fields, errs}
    end
  end

  defp claim_errs(fields, errs, where) do
    e = fn errs, m -> errs ++ ["#{where}: #{m}"] end

    errs =
      if Map.has_key?(fields, "label") and fields["label"] not in @labels,
        do: e.(errs, "label must be observed, inferred or speculative"),
        else: errs

    errs =
      if fields["confidence"] != nil and fields["confidence"] not in @confidence,
        do: e.(errs, "confidence must be low, med or high"),
        else: errs

    case Map.fetch(fields, "evidence") do
      :error ->
        errs

      {:ok, l} when is_list(l) ->
        if Enum.all?(l, &(is_map(&1) and &1["type"] in @evidence and &1["ref"] not in [nil, ""])),
          do: errs,
          else: e.(errs, "each evidence needs type (#{Enum.join(@evidence, "|")}) and ref")

      _ ->
        e.(errs, "evidence must be a list of {type, ref}")
    end
  end

  defp complete(%{"kind" => "figure"} = b, errs, w) do
    errs
    |> add_if(blank?(b["caption"]), "#{w}: a figure needs a caption")
    |> add_if(blank?(b["made_by"]), "#{w}: a figure needs made_by (the script or command that made it)")
    |> add_if(blank?(b["blob"]) and blank?(b["attachment"]), "#{w}: a figure needs a blob or an attachment path")
  end

  defp complete(%{"kind" => "claim"} = b, errs, w) do
    errs
    |> add_if(blank?(b["text"]), "#{w}: a claim needs text")
    |> add_if(blank?(b["label"]), "#{w}: a claim needs a label (observed, inferred or speculative)")
  end

  defp complete(%{"kind" => "decision"} = b, errs, w),
    do:
      add_if(
        errs,
        blank?(b["ask"]),
        "#{w}: a decision block points at an ask (create it with hub_ask; the ask id goes in ask)"
      )

  defp complete(_, errs, _), do: errs

  @needs ~w(answer land run deploy)

  @doc """
  A done-when item (spec 1.2) as `%{"text", "state" => open|done|dropped, "need", "note", "evidence"}`. Legacy
  `[text, done]` pairs and bare strings read as items without a need.
  """
  def goal_item(x) do
    case Polianka.Boundary.Ledger.parse_done_when(x) do
      {:ok, item} ->
        item

      {:error, why} ->
        Polianka.Boundary.rejected(:ledger_done_when, x, why)
        %{"text" => inspect(x), "state" => "open"}
    end
  end

  # closing needs evidence of the item's need; dropping needs a reason (spec 1.2)
  defp goal_error(%{"text" => t} = i) do
    ev = to_string(i["evidence"] || "") |> String.trim()
    q = "done_when \"#{trunc(t, 40)}\": "

    cond do
      i["need"] != nil and i["need"] not in @needs ->
        q <> "need must be one of #{Enum.join(@needs, "|")}"

      i["state"] == "dropped" and to_string(i["note"] || "") == "" ->
        q <> "dropping needs a reason in note"

      i["state"] != "done" ->
        nil

      ev == "" ->
        q <>
          "closing needs evidence: answer → a claim id (the id hub_claim returned), land → a commit sha, run → a job or watch id, deploy → the deploy event"

      i["need"] == "answer" and not Regex.match?(~r/^(r_[0-9A-Za-z]+|[0-9A-Za-z]{26})$/, ev) ->
        q <> "need answer closes with a claim id (the id hub_claim returned)"

      i["need"] == "land" and not Regex.match?(~r/^[0-9a-f]{7,40}$/, ev) ->
        q <> "need land closes with a commit sha"

      true ->
        nil
    end
  end

  defp add_if(errs, nil, _), do: errs
  defp add_if(errs, true, m), do: errs ++ [m]
  defp add_if(errs, m, m) when is_binary(m), do: errs ++ [m]
  defp add_if(errs, _, _), do: errs
  defp blank?(v), do: v == nil or String.trim(to_string(v)) == ""

  # ≤ 12 top-level blocks: the oldest text/list/table/link fold into history
  defp fold(blocks, folded, _rev, errs) when length(blocks) <= @max_blocks, do: {blocks, folded, errs}

  defp fold(blocks, folded, rev, errs) do
    case blocks
         |> Enum.filter(&(&1["kind"] in @foldable and &1["rev"] != rev))
         |> Enum.min_by(& &1["rev"], fn -> nil end) do
      nil ->
        {blocks, folded, errs ++ ["the report has #{length(blocks)} blocks (max #{@max_blocks}); remove or merge some"]}

      old ->
        fold(List.delete(blocks, old), Enum.take(folded ++ [old], -50), rev, errs)
    end
  end

  @doc "`+1 claim · now changed · −1 list` and the changed block ids."
  def diff_line(before, after_) do
    b = Map.new(before, &{&1["id"], &1})
    a = MapSet.new(after_, & &1["id"])
    strip = &Map.put(&1, "rev", 0)

    {added, edited, changed} =
      Enum.reduce(after_, {[], [], []}, fn x, {ad, ed, ch} ->
        case b[x["id"]] do
          nil -> {ad ++ [x["kind"]], ed, ch ++ [x["id"]]}
          o -> if strip.(o) != strip.(x), do: {ad, ed ++ [x["kind"]], ch ++ [x["id"]]}, else: {ad, ed, ch}
        end
      end)

    removed = for x <- before, not MapSet.member?(a, x["id"]), do: x["kind"]
    count = fn l -> l |> Enum.frequencies() |> Enum.sort_by(fn {k, _} -> Enum.find_index(l, &(&1 == k)) end) end

    parts =
      Enum.map(count.(added), fn {k, n} -> "+#{n} #{k}" end) ++
        Enum.map(count.(edited), fn
          {"now", _} -> "now changed"
          {k, n} -> "#{plural(n, k)} changed"
        end) ++
        Enum.map(count.(removed), fn {k, n} -> "−#{n} #{k}" end)

    moved = parts == [] and Enum.map(before, & &1["id"]) != Enum.map(after_, & &1["id"])

    %{
      line: if(parts != [], do: Enum.join(parts, " · "), else: if(moved, do: "reordered", else: "no change")),
      changed: changed
    }
  end

  defp plural(n, k), do: "#{n} #{k}#{if n == 1, do: "", else: "s"}"

  @doc "The agent's view: ids + gists, ≤ 400 tokens."
  def outline(nil), do: "No report yet."

  def outline(doc) do
    head =
      "report v#{doc["rev"]} (#{doc["variant"] || "full"})" <>
        if(doc["result"], do: " · result: #{trunc(doc["result"], 160)}", else: " · no result line yet")

    lines =
      [head] ++
        if(doc["pin"] not in [nil, []], do: ["pinned: #{Enum.join(doc["pin"], ", ")}"], else: []) ++
        Enum.map(doc["blocks"] || [], &"- #{&1["id"]} [#{&1["kind"]}] #{trunc(gist(&1), 140)}") ++
        if((doc["folded"] || []) != [], do: ["(#{length(doc["folded"])} older block(s) folded into history)"], else: [])

    out = Enum.join(lines, "\n")

    if String.length(out) > @outline_chars,
      do: (String.slice(out, 0, @outline_chars - 20) |> String.replace(~r/\n[^\n]*$/, "")) <> "\n… (outline cut)",
      else: out
  end

  @doc "One-line gist of a block."
  def gist(b) do
    one = fn s -> s |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim() end
    items = if is_list(b["items"]), do: b["items"], else: []

    case b["kind"] do
      "now" ->
        gist_now(b, one)

      "claim" ->
        "[#{b["label"]}#{if b["confidence"], do: ", #{b["confidence"]}"}] #{one.(b["text"])}#{if b["result"], do: " (#{b["result"]})"}"

      "figure" ->
        one.(b["caption"])

      "table" ->
        "#{if one.(b["title"]) == "", do: "table", else: one.(b["title"])} (#{length(List.wrap(b["rows"]))} rows)"

      "decision" ->
        "#{one.(b["title"])} (ask #{b["ask"]})"

      "link" ->
        "#{one.(b["title"])} → #{b["href"]}"

      "text" ->
        if one.(b["title"]) == "", do: one.(b["md"]), else: one.(b["title"])

      k ->
        gist_items(k, b, items, one)
    end
  end

  defp gist_now(b, one) do
    dw = if is_list(b["done_when"]), do: b["done_when"], else: []
    d = one.(b["doing"])

    "#{if d == "", do: "—", else: d}#{if b["next"], do: " → next: #{one.(b["next"])}"}" <>
      if(dw != [], do: " · done #{Enum.count(dw, &(goal_item(&1)["state"] == "done"))}/#{length(dw)}", else: "")
  end

  defp gist_items(k, b, items, one) do
    first =
      case items do
        [] -> ""
        [s | _] when is_binary(s) -> " — " <> one.(s)
        [m | _] when is_map(m) -> " — " <> one.(m["msg"] || JSON.encode!(m))
        [x | _] -> " — " <> one.(inspect(x))
      end

    "#{if one.(b["title"]) == "", do: k, else: one.(b["title"])}: #{length(items)} item(s)#{first}"
  end

  defp trunc(s, n) do
    s = to_string(s)
    if String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s
  end

  @doc "hub_status → Now doing/next. nil when nothing changes."
  def set_now(nil, _, _), do: nil

  def set_now(doc, doing, next) do
    case Enum.find(List.wrap(doc["blocks"]), &(&1["kind"] == "now")) do
      nil ->
        nil

      now ->
        nn =
          now
          |> then(
            &if(doing not in [nil, ""], do: Map.put(&1, "doing", String.slice(to_string(doing), 0, 500)), else: &1)
          )
          |> then(&if(next not in [nil, ""], do: Map.put(&1, "next", String.slice(to_string(next), 0, 500)), else: &1))

        if nn == now,
          do: nil,
          else: Map.put(doc, "blocks", Enum.map(doc["blocks"], &if(&1["id"] == now["id"], do: nn, else: &1)))
    end
  end

  @doc "A post of session `sid` that no result owns (`result_posts` are the posts of its results)."
  def loose_post?(p, sid, result_posts) do
    links = if is_map(p["links"]), do: p["links"], else: %{}
    p["node"] == sid and is_nil(p["result_id"]) and links["result"] == nil and p["id"] not in result_posts
  end
end
