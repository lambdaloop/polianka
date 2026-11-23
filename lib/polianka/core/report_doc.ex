defmodule Polianka.Core.ReportDoc do
  @moduledoc """
  Pure port of reports.ts `update()` / `outline()` / `setNow()`: validate report_update
  ops (set|add|remove|move, `after`), wrap a markdown body as a text block, pin in the
  doc, one-line errors with nothing changed, diff line, outline reply.
  """

  @kinds ~w(now text list figure table claim commits assumptions notdone decision link)
  @labels ~w(observed inferred speculative)
  @confidence ~w(low med high)
  @evidence ~w(output commit figure paper result history)
  @max_blocks 12
  @foldable ~w(text list table link)
  @outline_chars 1600
  @fields %{
    "now" => ~w(doing next done_when), "text" => ~w(title md), "list" => ~w(title items),
    "table" => ~w(title columns rows), "figure" => ~w(blob attachment caption made_by),
    "claim" => ~w(text label confidence evidence result), "commits" => ~w(items),
    "assumptions" => ~w(items), "notdone" => ~w(items), "decision" => ~w(ask title), "link" => ~w(title href)
  }

  def kinds, do: @kinds

  @doc """
  Apply args to doc. `opts`: `rev` (new rev), `ts`, `upload` (path -> blob hex | nil).
  Returns {:ok, doc, info} | {:noop, info} | {:error, msg}.
  info: %{"diff_line", "changed_blocks", "figure_ids", "ops", "notes"}.
  """
  def update(doc, a, opts) do
    rev = opts[:rev]
    upload = opts[:upload] || fn _ -> nil end
    ops = if is_list(a["ops"]), do: a["ops"], else: []
    ops = if is_binary(a["body"]) and String.trim(a["body"]) != "", do: ops ++ [%{"op" => "add", "kind" => "text", "md" => String.trim(a["body"])}], else: ops
    # legacy top-level next: Now's next
    ops = if Map.has_key?(a, "next") and a["next"] != nil, do: [%{"op" => "set", "id" => "now", "next" => a["next"]} | ops], else: ops
    has = fn k -> Map.has_key?(a, k) end

    with :ok <- (if ops == [] and not Enum.any?(~w(result title subtitle pin), has),
                   do: {:error, "report_update needs ops (set|add|remove|move), a markdown body, a result line or pin"}, else: :ok),
         {:ok, pin} <- pin(a) do
      blocks0 = List.wrap(doc["blocks"])
      folded0 = List.wrap(doc["folded"])
      {blocks, folded, applied, errs} =
        ops |> Enum.with_index(1) |> Enum.reduce({blocks0, folded0, [], []}, fn {o, n}, acc -> op(o, n, rev, acc) end)
      errs = errs ++ Enum.flat_map(blocks, &if(&1["rev"] == rev, do: complete(&1), else: []))
      {result, errs} =
        if has.("result") do
          r = if a["result"] == nil, do: nil, else: a["result"] |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 800) |> blank_nil()
          spec = r && Enum.find(blocks, &(&1["kind"] == "claim" and &1["label"] == "speculative" and String.trim(to_string(&1["text"])) == r))
          {r, if(spec, do: errs ++ ["result: #{spec["id"]} is speculative; a speculative claim can't be the result line"], else: errs)}
        else
          {doc["result"], errs}
        end
      {blocks, folded, errs} = fold(blocks, folded, rev, errs)
      errs = Enum.uniq(errs)

      if errs != [] do
        {:error, "report_update refused, nothing changed:\n" <> Enum.join(errs, "\n")}
      else
        blocks = Enum.map(blocks, fn
          %{"kind" => "figure", "rev" => ^rev} = b when not is_map_key(b, "blob") or :erlang.map_get("blob", b) in [nil, ""] ->
            case b["attachment"] && upload.(to_string(b["attachment"])) do
              h when is_binary(h) -> Map.put(b, "blob", h)
              _ -> b
            end
          b -> b
        end)
        figs = for %{"kind" => "figure", "rev" => ^rev, "blob" => h} <- blocks, is_binary(h), do: h
        {dl, changed} = diff_line(blocks0, blocks)
        pin_changed = pin != nil and pin != (doc["pin"] || [])
        line =
          [if(dl != "no change", do: dl), if(result != doc["result"], do: "result line changed"),
           if(pin_changed, do: if(pin == [], do: "pins cleared", else: "pinned #{length(pin)}"))]
          |> Enum.reject(&is_nil/1) |> Enum.join(" · ") |> blank_nil() || "no change"
        doc = doc |> Map.merge(%{"rev" => rev, "blocks" => blocks, "folded" => folded, "result" => result, "updated_at" => opts[:ts]})
        doc = cond do
          pin == nil -> doc
          pin == [] -> Map.delete(doc, "pin")
          true -> Map.put(doc, "pin", pin)
        end
        doc = if is_binary(a["title"]) and String.trim(a["title"]) != "", do: Map.put(doc, "title", String.slice(String.trim(a["title"]), 0, 200)), else: doc
        doc = if has.("subtitle"), do: Map.put(doc, "subtitle", a["subtitle"] && String.slice(String.trim(to_string(a["subtitle"])), 0, 400)), else: doc
        {:ok, doc, %{"diff_line" => line, "changed_blocks" => changed, "figure_ids" => figs, "ops" => Enum.reverse(applied)}}
      end
    end
  end

  defp pin(a) do
    cond do
      not Map.has_key?(a, "pin") -> {:ok, nil}
      a["pin"] == nil -> {:ok, []}
      not is_list(a["pin"]) -> {:error, "report_update refused, nothing changed:\npin must be a list of 1–3 post or result ids ([] clears it)"}
      true ->
        raw = a["pin"] |> Enum.map(&String.trim(to_string(&1))) |> Enum.reject(&(&1 == "")) |> Enum.uniq()
        bad = Enum.reject(raw, &Regex.match?(~r/^[pr]_[0-9A-Za-z]+$/, &1))
        cond do
          length(raw) > 3 -> {:error, "report_update refused, nothing changed:\npin names at most 3 posts or results"}
          bad != [] -> {:error, "report_update refused, nothing changed:\npin: #{Enum.join(bad, ", ")} is not one of your post or result ids"}
          true -> {:ok, raw}
        end
    end
  end

  defp op(o, n, rev, {blocks, folded, applied, errs}) do
    o = if is_map(o), do: o, else: %{}
    id = o["id"]
    where = "op #{n} (#{o["op"] || "?"}#{if id, do: " #{id}", else: ""})"
    cur = id && Enum.find(blocks, &(&1["id"] == id))
    err = fn e -> {blocks, folded, applied, errs ++ ["#{where}: #{e}"]} end

    cond do
      o["op"] not in ~w(set add remove move) -> err.("op must be set, add, remove or move")
      o["op"] in ~w(remove move) and cur == nil -> err.("no block #{id || "(id missing)"}")
      o["op"] in ~w(remove move) and cur["id"] == "now" -> err.("now always stays first")
      o["op"] == "remove" ->
        {Enum.reject(blocks, &(&1["id"] == id)), folded, [%{"op" => "remove", "id" => id} | applied], errs}
      o["op"] == "move" ->
        {bs, e} = place(Enum.reject(blocks, &(&1["id"] == id)), cur, Map.get(o, "after"))
        {bs, folded, [%{"op" => "move", "id" => id} | applied], errs ++ e}
      o["op"] == "set" and cur != nil ->
        if o["kind"] && o["kind"] != cur["kind"] do
          err.("#{id} is a #{cur["kind"]}; remove it and add a #{o["kind"]}")
        else
          {_, fields, e} = norm(cur["kind"], o, where)
          nb = cur |> Map.merge(fields) |> Map.put("rev", rev)
          {bs, e2} =
            if Map.has_key?(o, "after") and id != "now",
              do: place(Enum.reject(blocks, &(&1["id"] == id)), nb, o["after"]),
              else: {Enum.map(blocks, &if(&1["id"] == id, do: nb, else: &1)), []}
          {bs, folded, [%{"op" => "set", "id" => id, "kind" => cur["kind"]} | applied], errs ++ e ++ e2}
        end
      o["kind"] in [nil, ""] ->
        others = Enum.join(@kinds -- ["now"], ", ")
        err.(if(o["op"] == "set", do: "no block #{id}; to add one give its kind", else: "add needs a kind") <> " (#{others})")
      o["kind"] == "now" -> err.("there is one now block; use set on id now")
      id && Enum.any?(blocks ++ folded, &(&1["id"] == id)) -> err.("block #{id} exists; use set")
      true ->
        {kind, fields, e} = norm(o["kind"], o, where)
        nid = if id, do: String.slice(to_string(id), 0, 40), else: next_id(kind, blocks ++ folded)
        b = Map.merge(fields, %{"id" => nid, "kind" => kind, "rev" => rev})
        {bs, e2} = place(blocks, b, Map.get(o, "after", :append))
        {bs, folded, [%{"op" => "add", "id" => nid, "kind" => kind} | applied], errs ++ e ++ e2}
    end
  end

  # after: absent → append; nil → right after now; id → after it
  defp place(blocks, b, :append), do: {blocks ++ [b], []}
  defp place(blocks, b, after_id) do
    target = if after_id == nil, do: "now", else: after_id
    case Enum.find_index(blocks, &(&1["id"] == target)) do
      nil when after_id == nil -> {[b | blocks], []}
      nil -> {blocks ++ [b], ["#{b["id"]}: after \"#{after_id}\" is not a block"]}
      i -> {List.insert_at(blocks, i + 1, b), []}
    end
  end

  defp next_id(kind, all) do
    Stream.iterate(1, &(&1 + 1)) |> Enum.find(fn i -> not Enum.any?(all, &(&1["id"] == "#{kind}-#{i}")) end) |> then(&"#{kind}-#{&1}")
  end

  defp norm(kind, f, where) do
    if kind not in @kinds do
      rest = Map.drop(f, ~w(op id kind after))
      md = cond do
        is_binary(rest["md"]) -> rest["md"]
        is_binary(rest["text"]) -> rest["text"]
        true -> JSON.encode!(rest)
      end
      {"text", %{"title" => rest["title"] || kind, "md" => md}, []}
    else
      fields = Map.take(f, @fields[kind])
      errs =
        if kind == "claim" do
          [if(Map.has_key?(fields, "label") and fields["label"] not in @labels, do: "#{where}: label must be observed, inferred or speculative"),
           if(fields["confidence"] != nil and fields["confidence"] not in @confidence, do: "#{where}: confidence must be low, med or high"),
           case fields["evidence"] do
             nil -> nil
             l when is_list(l) -> if Enum.all?(l, &(is_map(&1) and &1["type"] in @evidence and &1["ref"] not in [nil, ""])), do: nil, else: "#{where}: each evidence needs type (#{Enum.join(@evidence, "|")}) and ref"
             _ -> "#{where}: evidence must be a list of {type, ref}"
           end]
        else
          []
        end
      {fields, errs} =
        case {kind, fields["done_when"]} do
          {"now", nil} -> {fields, errs}
          {"now", l} when is_list(l) ->
            {Map.put(fields, "done_when", Enum.map(l, fn
              [t, d | _] -> [to_string(t), d in [true, 1, "true"]]
              t when is_binary(t) -> [t, false]
              m when is_map(m) -> [to_string(m["text"] || ""), !!m["done"]]
              x -> [to_string(x), false]
            end)), errs}
          {"now", _} -> {fields, errs ++ ["#{where}: done_when must be a list of [text, done]"]}
          _ -> {fields, errs}
        end
      errs = if Map.has_key?(fields, "items") and not is_list(fields["items"]), do: errs ++ ["#{where}: items must be a list"], else: errs
      {kind, fields, Enum.reject(errs, &is_nil/1)}
    end
  end

  defp complete(%{"kind" => "figure"} = b) do
    w = "block #{b["id"]}"
    [if(blank?(b["caption"]), do: "#{w}: a figure needs a caption"),
     if(blank?(b["made_by"]), do: "#{w}: a figure needs made_by (the script or command that made it)"),
     if(blank?(b["blob"]) and blank?(b["attachment"]), do: "#{w}: a figure needs a blob or an attachment path")] |> Enum.reject(&is_nil/1)
  end
  defp complete(%{"kind" => "claim"} = b) do
    w = "block #{b["id"]}"
    [if(blank?(b["text"]), do: "#{w}: a claim needs text"),
     if(blank?(b["label"]), do: "#{w}: a claim needs a label (observed, inferred or speculative)")] |> Enum.reject(&is_nil/1)
  end
  defp complete(%{"kind" => "decision"} = b),
    do: if(blank?(b["ask"]), do: ["block #{b["id"]}: a decision block points at an ask (create it with hub_ask; the ask id goes in ask)"], else: [])
  defp complete(_), do: []

  defp fold(blocks, folded, rev, errs) when length(blocks) > @max_blocks do
    case blocks |> Enum.filter(&(&1["kind"] in @foldable and &1["rev"] != rev)) |> Enum.sort_by(& &1["rev"]) do
      [old | _] -> fold(Enum.reject(blocks, &(&1["id"] == old["id"])), Enum.take(folded ++ [old], -50), rev, errs)
      [] -> {blocks, folded, errs ++ ["the report has #{length(blocks)} blocks (max #{@max_blocks}); remove or merge some"]}
    end
  end
  defp fold(blocks, folded, _rev, errs), do: {blocks, folded, errs}

  @doc "`+1 claim · now changed · −1 list`"
  def diff_line(before, after_) do
    b = Map.new(before, &{&1["id"], &1})
    a = MapSet.new(after_, & &1["id"])
    strip = &Map.delete(&1, "rev")
    {added, edited, changed} =
      Enum.reduce(after_, {[], [], []}, fn x, {ad, ed, ch} ->
        case b[x["id"]] do
          nil -> {ad ++ [x["kind"]], ed, ch ++ [x["id"]]}
          o -> if strip.(o) != strip.(x), do: {ad, ed ++ [x["kind"]], ch ++ [x["id"]]}, else: {ad, ed, ch}
        end
      end)
    removed = for x <- before, not MapSet.member?(a, x["id"]), do: x["kind"]
    parts =
      Enum.map(counts(added), fn {k, n} -> "+#{n} #{k}" end) ++
        Enum.map(counts(edited), fn {"now", _} -> "now changed"; {k, n} -> "#{plural(n, k)} changed" end) ++
        Enum.map(counts(removed), fn {k, n} -> "−#{n} #{k}" end)
    line = cond do
      parts != [] -> Enum.join(parts, " · ")
      Enum.map(before, & &1["id"]) != Enum.map(after_, & &1["id"]) -> "reordered"
      true -> "no change"
    end
    {line, changed}
  end

  defp counts(l), do: Enum.reduce(l, [], fn k, acc -> if List.keymember?(acc, k, 0), do: List.keyreplace(acc, k, 0, {k, elem(List.keyfind(acc, k, 0), 1) + 1}), else: acc ++ [{k, 1}] end)
  defp plural(n, k), do: "#{n} #{k}#{if n == 1, do: "", else: "s"}"

  @doc "One-line gist of a block."
  def gist(b) do
    one = fn s -> s |> to_string() |> String.replace(~r/\s+/, " ") |> String.trim() end
    case b["kind"] do
      "now" ->
        dw = List.wrap(b["done_when"])
        done = Enum.count(dw, fn [_, d | _] -> d; _ -> false end)
        "#{blank_nil(one.(b["doing"])) || "—"}#{if b["next"], do: " → next: #{one.(b["next"])}", else: ""}#{if dw != [], do: " · done #{done}/#{length(dw)}", else: ""}"
      "claim" -> "[#{b["label"]}#{if b["confidence"], do: ", #{b["confidence"]}", else: ""}] #{one.(b["text"])}#{if b["result"], do: " (#{b["result"]})", else: ""}"
      "figure" -> one.(b["caption"])
      "table" -> "#{blank_nil(one.(b["title"])) || "table"} (#{length(List.wrap(b["rows"]))} rows)"
      "decision" -> "#{one.(b["title"])} (ask #{b["ask"]})"
      "link" -> "#{one.(b["title"])} → #{b["href"]}"
      "text" -> blank_nil(one.(b["title"])) || one.(b["md"])
      k ->
        items = List.wrap(b["items"])
        first = case items do
          [] -> ""
          [i | _] when is_binary(i) -> " — " <> one.(i)
          [i | _] when is_map(i) -> " — " <> one.(i["msg"] || JSON.encode!(i))
          [i | _] -> " — " <> one.(inspect(i))
        end
        "#{blank_nil(one.(b["title"])) || k}: #{length(items)} item(s)#{first}"
    end
  end

  @doc "The agent's view: ids + gists, ≤ 1600 chars."
  def outline(nil), do: "No report yet."
  def outline(doc) do
    r = doc["result"]
    lines =
      ["report v#{doc["rev"]} (#{doc["variant"] || "full"})" <> if(r, do: " · result: #{String.slice(r, 0, 160)}", else: " · no result line yet")] ++
        if(doc["pin"] not in [nil, []], do: ["pinned: #{Enum.join(doc["pin"], ", ")}"], else: []) ++
        Enum.map(List.wrap(doc["blocks"]), &"- #{&1["id"]} [#{&1["kind"]}] #{String.slice(gist(&1), 0, 140)}") ++
        if(List.wrap(doc["folded"]) != [], do: ["(#{length(doc["folded"])} older block(s) folded into history)"], else: [])
    out = Enum.join(lines, "\n")
    if String.length(out) > @outline_chars,
      do: (out |> String.slice(0, @outline_chars - 20) |> String.replace(~r/\n[^\n]*$/, "")) <> "\n… (outline cut)",
      else: out
  end

  @doc "hub_status → Now doing/next. nil when nothing changes."
  def set_now(nil, _, _), do: nil
  def set_now(doc, doing, next) do
    case Enum.find(List.wrap(doc["blocks"]), &(&1["kind"] == "now")) do
      nil -> nil
      now ->
        nn = now
             |> then(&if(doing not in [nil, ""], do: Map.put(&1, "doing", String.slice(to_string(doing), 0, 500)), else: &1))
             |> then(&if(next not in [nil, ""], do: Map.put(&1, "next", String.slice(to_string(next), 0, 500)), else: &1))
        if nn == now, do: nil, else: Map.put(doc, "blocks", Enum.map(doc["blocks"], &if(&1["id"] == now["id"], do: nn, else: &1)))
    end
  end

  defp blank?(v), do: v in [nil, ""] or (is_binary(v) and String.trim(v) == "")
  defp blank_nil(""), do: nil
  defp blank_nil(s), do: s
end
