defmodule Polianka.Tools.Hub.Inline do
  @moduledoc """
  Inline `table`/`tables` and `markdown`/`details` arguments of hub_post and
  hub_result (TS tables.ts, markdown.ts, root.ts:2373-2412). Tables become
  `kind: "table"` attachments with `meta.table` (rows inline when small) and a
  CSV blob; markdown snippets become `kind: "markdown"` attachments with
  `{title, words, headings, preview, doc}` meta and a markdown blob.

  Blobs are stored best-effort through `Polianka.Blobs` (content addressed, so a
  retried build stores the same bytes); the attachment metadata carries enough
  to render inline without the blob.
  """

  @max_cols 60
  @max_rows 200_000
  @inline_rows 200
  @inline_bytes 96 * 1024
  @format ~r/^(,?)(?:\.(\d{1,2}))?([fe%dg])$/

  @doc "Validated tables from args (`table` single, `tables` list; at most 8). Raises ArgumentError."
  def tables(a) do
    out =
      if(a["table"] != nil, do: [norm_table(a["table"], "table")], else: []) ++
        case a["tables"] do
          nil -> []
          l when is_list(l) -> l |> Enum.with_index() |> Enum.map(fn {t, i} -> norm_table(t, "tables[#{i}]") end)
          _ -> raise ArgumentError, "tables: an array of {columns, rows}"
        end

    if length(out) > 8, do: raise(ArgumentError, "tables: at most 8 per post")
    out
  end

  defp norm_table(r, label) when is_map(r) do
    rows = r["rows"]
    unless is_list(rows), do: raise(ArgumentError, "#{label}.rows: an array of rows (arrays or objects)")

    if length(rows) > @max_rows,
      do: raise(ArgumentError, "#{label}.rows: at most #{@max_rows} (write a CSV/parquet and attach it)")

    cols = norm_columns(r["columns"], rows, label)

    if length(cols) > @max_cols, do: raise(ArgumentError, "#{label}.columns: at most #{@max_cols}")
    names = Enum.map(cols, & &1["name"])

    if d = (names -- Enum.uniq(names)) |> List.first(),
      do: raise(ArgumentError, "#{label}.columns: duplicate name #{inspect(d)}")

    n = length(cols)

    rows = norm_rows(rows, names, n, label)

    title =
      if r["title"] == nil,
        do: nil,
        else: r["title"] |> to_string() |> String.trim() |> String.slice(0, 200) |> nilify()

    note = if r["note"] == nil, do: nil, else: r["note"] |> to_string() |> String.slice(0, 2000) |> nilify()
    %{"title" => title, "columns" => cols, "rows" => rows, "note" => note, "highlight" => r["highlight"] != false}
  end

  defp norm_table(_, label), do: raise(ArgumentError, "#{label}: {columns, rows, title?}")

  defp norm_columns(nil, rows, label) do
    names = rows |> Enum.filter(&is_map/1) |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()
    if names == [], do: raise(ArgumentError, "#{label}.columns: required unless rows are objects")
    Enum.map(names, &%{"name" => &1})
  end

  defp norm_columns([_ | _] = l, _rows, _label), do: l |> Enum.with_index() |> Enum.map(fn {c, i} -> col(c, i) end)
  defp norm_columns(_, _rows, label), do: raise(ArgumentError, "#{label}.columns: a non-empty array")

  defp norm_rows(rows, names, n, label) do
    rows
    |> Enum.with_index()
    |> Enum.map(fn
      {row, i} when is_list(row) ->
        if length(row) > n, do: raise(ArgumentError, "#{label}.rows[#{i}]: #{length(row)} cells for #{n} columns")
        cells = row |> Enum.with_index() |> Enum.map(fn {v, j} -> cell(v, "rows[#{i}][#{j}]") end)
        cells ++ List.duplicate(nil, n - length(cells))

      {row, i} when is_map(row) ->
        Enum.map(names, &cell(row[&1], "rows[#{i}].#{&1}"))

      {_, i} ->
        raise ArgumentError, "#{label}.rows[#{i}]: an array or an object"
    end)
  end

  defp nilify(""), do: nil
  defp nilify(s), do: s

  defp cell(nil, _), do: nil
  defp cell(v, _) when is_number(v) or is_binary(v) or is_boolean(v), do: v
  defp cell(%{"value" => v}, w), do: cell(v, w)
  defp cell(_, w), do: raise(ArgumentError, "table: #{w} must be a number, string, boolean or null")

  defp col(c, i) when is_binary(c) do
    if String.trim(c) == "", do: raise(ArgumentError, "table.columns[#{i}]: empty name")
    %{"name" => String.trim(c)}
  end

  defp col(%{"name" => name} = o, i) when is_binary(name) do
    if String.trim(name) == "",
      do: raise(ArgumentError, "table.columns[#{i}]: a name or {name, unit?, format?, better?}")

    c = %{"name" => String.trim(name)}
    c = if o["unit"] not in [nil, ""], do: Map.put(c, "unit", o["unit"] |> to_string() |> String.slice(0, 20)), else: c

    c =
      if o["format"] not in [nil, ""] do
        unless Regex.match?(@format, to_string(o["format"])),
          do: raise(ArgumentError, "table.columns[#{i}].format: one of .3f .1% .2e ,d .3g (got #{o["format"]})")

        Map.put(c, "format", to_string(o["format"]))
      else
        c
      end

    c =
      case o["better"] do
        nil -> c
        b when b in ["higher", "lower"] -> Map.put(c, "better", b)
        _ -> raise ArgumentError, ~s(table.columns[#{i}].better: "higher" or "lower")
      end

    case o["align"] do
      nil -> c
      a when a in ["left", "right", "center"] -> Map.put(c, "align", a)
      _ -> raise ArgumentError, "table.columns[#{i}].align: left|right|center"
    end
  end

  defp col(_, i), do: raise(ArgumentError, "table.columns[#{i}]: a name or {name, unit?, format?, better?}")

  @doc "CSV with raw values."
  def csv(t) do
    [Enum.map(t["columns"], &csv_field(&1["name"])) | Enum.map(t["rows"], &Enum.map(&1, fn v -> csv_field(v) end))]
    |> Enum.map_join("\n", &Enum.join(&1, ","))
    |> Kernel.<>("\n")
  end

  defp csv_field(nil), do: ""

  defp csv_field(v) do
    s = to_string(v)
    if String.match?(s, ~r/[",\n\r]/), do: ~s("#{String.replace(s, "\"", "\"\"")}"), else: s
  end

  @doc "Short markdown rendering of a table (tool result preview)."
  def table_md(t, max_rows \\ 15) do
    esc = &(&1 |> String.replace("|", "\\|") |> String.replace("\n", " "))
    head = Enum.map(t["columns"], fn c -> esc.(c["name"] <> if(c["unit"], do: " (#{c["unit"]})", else: "")) end)
    shown = Enum.take(t["rows"], max_rows)
    body = Enum.map(shown, fn r -> Enum.map(r, &esc.(if(&1 == nil, do: "", else: to_string(&1)))) end)

    lines =
      ["| " <> Enum.join(head, " | ") <> " |", "| " <> Enum.map_join(head, " | ", fn _ -> "---" end) <> " |"] ++
        Enum.map(body, &("| " <> Enum.join(&1, " | ") <> " |")) ++
        if(length(t["rows"]) > length(shown), do: ["(#{length(t["rows"]) - length(shown)} more rows)"], else: [])

    if(t["title"], do: "**#{esc.(t["title"])}**\n\n", else: "") <> Enum.join(lines, "\n")
  end

  @doc """
  Store that holds a topic's inline attachment blobs: the `:test_blob_store` seam when a test sets it,
  else the topic's own store (`Topic.Store.name/1`), which is the file the topic's events are written to.
  """
  def blob_store(topic) do
    case Polianka.Config.get(:test_blob_store) do
      Polianka.EventStore -> Polianka.Topic.Store.name(topic)
      seam -> seam
    end
  end

  @doc "Table attachments (`stem` names the CSVs). `opts` may carry `put_opts: [store: ...]`."
  def table_attachments(tables, stem, opts \\ []) do
    tables
    |> Enum.with_index(1)
    |> Enum.map(fn {t, i} ->
      name = "#{stem}-#{i}#{if t["title"], do: "-" <> slug(t["title"], 40), else: ""}.csv"
      data = csv(t)
      sha = store(data, "text/csv", opts)

      meta = %{
        "title" => t["title"],
        "columns" => t["columns"],
        "total_rows" => length(t["rows"]),
        "note" => t["note"],
        "highlight" => t["highlight"]
      }

      meta =
        if length(t["rows"]) <= @inline_rows and byte_size(JSON.encode!(t["rows"])) <= @inline_bytes,
          do: Map.put(meta, "rows", t["rows"]),
          else: meta

      %{
        "blob" => "sha256:#{sha}",
        "kind" => "table",
        "mime" => "text/csv",
        "bytes" => byte_size(data),
        "caption" => t["title"],
        "name" => name,
        "meta" => %{"table" => meta}
      }
    end)
  end

  @doc "Markdown snippets from args (`markdown` or `details`, one or a list; at most 8). Raises ArgumentError."
  def markdown(a) do
    raw = [a["markdown"], a["details"]] |> Enum.reject(&is_nil/1) |> Enum.flat_map(&List.wrap/1)
    many = length(raw) > 1

    out =
      raw
      |> Enum.with_index()
      |> Enum.map(fn
        {s, _} when is_binary(s) -> %{"title" => nil, "body" => s}
        {%{"body" => b} = r, _} when is_binary(b) -> %{"title" => r["title"] && to_string(r["title"]), "body" => b}
        {_, i} -> raise ArgumentError, "markdown#{if many, do: "[#{i}]"}: {title?, body}"
      end)

    if length(out) > 8, do: raise(ArgumentError, "markdown: at most 8 per post")
    if Enum.any?(out, &(String.trim(&1["body"]) == "")), do: raise(ArgumentError, "markdown.body: empty")
    out
  end

  @doc "Words, headings, title and preview of a markdown text (markdown.ts markdownMeta)."
  def md_meta(text, title \\ nil) do
    lines = text |> String.replace(~r/\r\n?/, "\n") |> String.split("\n")
    {heads, prose, _} = Enum.reduce(lines, {[], [], nil}, &md_line/2)
    words = length(Regex.scan(~r/[\p{L}\p{N}][\p{L}\p{N}'’_.-]*/u, text))
    first = List.first(heads)
    t = (title && String.trim(title) != "" && String.trim(title)) || (first && first["l"] <= 2 && first["t"]) || "notes"

    %{
      "title" => String.slice(t, 0, 200),
      "words" => words,
      "headings" => heads,
      "preview" => String.slice(md_preview(prose), 0, 360)
    }
  end

  # one line of the markdown scan: headings and prose outside fenced code blocks
  defp md_line(ln, {h, p, fence}) do
    f = Regex.run(~r/^\s{0,3}(`{3,}|~{3,})/, ln)

    cond do
      f && fence == nil ->
        {h, p, String.first(Enum.at(f, 1))}

      f != nil and String.first(Enum.at(f, 1)) == fence and Regex.match?(~r/^\s{0,3}(`{3,}|~{3,})\s*$/, ln) ->
        {h, p, nil}

      f || fence ->
        {h, p, fence}

      m = Regex.run(~r/^\s{0,3}(\#{1,6})\s+(.+?)\s*#*\s*$/, ln) ->
        [_, l, t] = m

        {if(length(h) < 40,
           do: h ++ [%{"l" => String.length(l), "t" => t |> strip() |> String.slice(0, 120)}],
           else: h
         ), p, fence}

      String.trim(ln) != "" ->
        {h, p ++ [ln], fence}

      true ->
        {h, p, fence}
    end
  end

  defp md_preview(prose) do
    Enum.reduce_while(prose, "", fn ln, acc ->
      if Regex.match?(~r/^\s*(\|[-: |]+\||[-*_]{3,}\s*$)/, ln) do
        {:cont, acc}
      else
        s =
          ln
          |> String.replace(~r/^\s*([>*+-]|\d+\.)\s+/, "")
          |> String.replace(~r/^\|/, "")
          |> String.replace("|", " · ")
          |> strip()

        acc = if s == "", do: acc, else: if(acc == "", do: s, else: acc <> "\n" <> s)
        if String.length(acc) > 320, do: {:halt, acc}, else: {:cont, acc}
      end
    end)
  end

  defp strip(s),
    do:
      s
      |> String.replace(~r/!\[([^\]]*)\]\([^)]*\)/, "\\1")
      |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/, "\\1")
      |> String.replace(~r/[`*_~]+/, "")
      |> String.trim()

  @doc "Markdown attachments; `doc` keys versions by topic + slug (same title posted again is the next version)."
  def markdown_attachments(snips, stem, topic, opts \\ []) do
    snips
    |> Enum.with_index(1)
    |> Enum.map_reduce(MapSet.new(), fn {s, i}, used ->
      body = String.replace(s["body"], ~r/\r\n?/, "\n")
      body = if String.ends_with?(body, "\n"), do: body, else: body <> "\n"

      body =
        if s["title"] && not Regex.match?(~r/^\s*#\s/, body), do: "# #{String.trim(s["title"])}\n\n" <> body, else: body

      meta = md_meta(body, s["title"])
      h = List.first(meta["headings"])
      base = slug(s["title"] || (h && h["l"] <= 2 && h["t"]) || "", 48)
      base = if base == "", do: "#{stem}-#{i}", else: base
      base = if MapSet.member?(used, base), do: "#{base}-#{i}", else: base
      name = base <> ".md"
      sha = store(body, "text/markdown", opts)
      doc = Path.join(["dev", "topics", to_string(topic), "notes", name])
      meta = Map.merge(meta, %{"doc" => doc, "path" => doc})

      {%{
         "blob" => "sha256:#{sha}",
         "kind" => "markdown",
         "mime" => "text/markdown",
         "bytes" => byte_size(body),
         "caption" => meta["title"],
         "name" => name,
         "meta" => meta
       }, MapSet.put(used, base)}
    end)
    |> elem(0)
  end

  @doc "Preview block for markdown attachments in the tool result."
  def markdown_preview(atts) do
    atts
    |> Enum.filter(&(&1["kind"] == "markdown"))
    |> Enum.map_join("\n\n", fn a ->
      "📝 #{a["meta"]["title"]} · #{a["meta"]["words"]} words\n#{a["meta"]["preview"]}"
    end)
  end

  defp slug(s, n) do
    s
    |> to_string()
    |> String.downcase()
    |> :unicode.characters_to_nfkd_binary()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
    |> String.slice(0, n)
  end

  defp store(data, mime, opts) do
    sha = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

    if Keyword.get(opts, :store, true), do: put_blob(sha, data, mime, Keyword.get(opts, :put_opts, []))
    sha
  end

  # a blob that could not be stored fails the call (rescued into an error result by Common.inline/4): the attachment
  # would otherwise point at a sha with no bytes behind it
  defp put_blob(sha, data, mime, extra) do
    {store, extra} = Keyword.pop(extra, :store, Polianka.Config.get(:test_blob_store))

    case Polianka.Blobs.put_hashed(sha, data, [mime: mime, origin: "inline", store: store] ++ extra) do
      {:error, e} -> raise ArgumentError, "could not store the attachment (#{inspect(e, limit: 3)})"
      _ -> :ok
    end
  catch
    :exit, e -> raise ArgumentError, "could not store the attachment (#{inspect(e, limit: 3)})"
  end
end
