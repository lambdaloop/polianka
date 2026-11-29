defmodule PoliankaWeb.SessionLive.Md do
  @moduledoc """
  A small, safe markdown renderer for transcript text (the Python hub uses markdown-it + bleach).

  Everything is HTML-escaped first; only the markup generated here is emitted. Supports fenced code,
  headings, lists, blockquotes, tables, rules, paragraphs (single newlines kept as `<br>`, like the
  hub's `breaks: true`), and inline code / bold / italic / strike / http(s) links.
  """

  @doc "Markdown → safe HTML (a Phoenix.HTML safe tuple)."
  def html(nil), do: {:safe, ""}
  def html(text), do: {:safe, render(to_string(text))}

  @doc "Markdown → HTML string."
  def render(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.split("\n")
    |> blocks([])
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  @doc "One line of inline markdown (newlines flattened)."
  def inline_html(text), do: {:safe, inline(text |> to_string() |> String.split() |> Enum.join(" "))}

  # ---- blocks ----

  defp blocks([], acc), do: acc

  defp blocks([line | rest] = lines, acc) do
    cond do
      String.trim(line) == "" ->
        blocks(rest, acc)

      m = Regex.run(~r/^\s{0,3}(```+|~~~+)\s*([\w+#.-]*)/, line) ->
        {html, rest} = fence_block(m, rest)
        blocks(rest, [html | acc])

      m = Regex.run(~r/^\s{0,3}(\#{1,6})\s+(.*?)\s*#*\s*$/, line) ->
        [_, h, t] = m
        n = String.length(h)
        blocks(rest, ["<h#{n}>#{inline(t)}</h#{n}>" | acc])

      Regex.match?(~r/^\s{0,3}([-*_])(\s*\1){2,}\s*$/, line) ->
        blocks(rest, ["<hr>" | acc])

      Regex.match?(~r/^\s{0,3}>/, line) ->
        {html, rest} = quote_block(lines)
        blocks(rest, [html | acc])

      list_item(line) ->
        {html, rest} = take_list(lines)
        blocks(rest, [html | acc])

      table_start?(lines) ->
        {html, rest} = take_table(lines)
        blocks(rest, [html | acc])

      true ->
        {para, rest} = take_para(lines, [])
        blocks(rest, [para_html(para) | acc])
    end
  end

  defp fence_block([_, fence, lang], rest) do
    {code, rest} = take_fence(rest, String.first(fence), String.length(fence), [])
    src = Enum.join(code, "\n")
    cls = if lang != "", do: ~s( class="language-#{esc(lang)}"), else: ""

    html =
      if String.downcase(lang) == "mermaid",
        do: mermaid(src),
        else: ~s(<pre><code#{cls}>#{esc(src)}</code></pre>)

    {html, rest}
  end

  defp quote_block(lines) do
    {q, rest} = Enum.split_while(lines, &Regex.match?(~r/^\s{0,3}>/, &1))
    inner = Enum.map(q, &Regex.replace(~r/^\s{0,3}>\s?/, &1, ""))
    body = inner |> blocks([]) |> Enum.reverse() |> Enum.join("\n")
    {"<blockquote>#{body}</blockquote>", rest}
  end

  defp para_html(para), do: "<p>" <> (para |> Enum.map(&inline(String.trim(&1))) |> Enum.join("<br>\n")) <> "</p>"

  # ```mermaid: the source stays in the page (shown if the diagram can't be drawn); /static/mermaid.js
  # draws it client-side. phx-update=ignore + a content id keep the drawn SVG across LiveView patches.
  defp mermaid(src) do
    id = "mmd-" <> (:crypto.hash(:sha256, src) |> binary_part(0, 6) |> Base.encode16(case: :lower))

    ~s(<div class="mmd" id="#{id}" phx-update="ignore" data-mermaid><pre class="mmd-src"><code class="language-mermaid">#{esc(src)}</code></pre></div>)
  end

  defp take_fence([], _c, _n, acc), do: {Enum.reverse(acc), []}

  defp take_fence([l | rest], c, n, acc) do
    if Regex.match?(~r/^\s{0,3}#{Regex.escape(c)}{#{n},}\s*$/, l),
      do: {Enum.reverse(acc), rest},
      else: take_fence(rest, c, n, [l | acc])
  end

  defp take_para([], acc), do: {Enum.reverse(acc), []}

  defp take_para([l | rest] = lines, acc) do
    if String.trim(l) == "" or (acc != [] and block_start?(l, rest)),
      do: {Enum.reverse(acc), lines},
      else: take_para(rest, [l | acc])
  end

  defp block_start?(l, rest) do
    Regex.match?(~r/^\s{0,3}(```|~~~|\#{1,6}\s|>)/, l) or list_item(l) != nil or table_start?([l | rest])
  end

  defp list_item(line) do
    case Regex.run(~r/^(\s*)([-*+]|\d{1,9}[.)])\s+(.*)$/, line) do
      [_, ind, mark, t] -> {String.length(ind), if(mark =~ ~r/^\d/, do: :ol, else: :ul), t, mark}
      _ -> nil
    end
  end

  defp take_list([first | _] = lines) do
    {ind0, type, _, mark} = list_item(first)
    {items, rest} = collect_items(lines, ind0, type, [])
    start = if type == :ol, do: Integer.parse(mark) |> elem(0), else: 1
    attr = if type == :ol and start != 1, do: ~s( start="#{start}"), else: ""

    lis =
      Enum.map(items, fn ls ->
        inner = ls |> blocks([]) |> Enum.reverse()
        # tight list: a single paragraph renders without <p>
        inner =
          case inner do
            ["<p>" <> _ = p | more] -> [String.replace_suffix(String.replace_prefix(p, "<p>", ""), "</p>", "") | more]
            x -> x
          end

        "<li>" <> Enum.join(inner, "\n") <> "</li>"
      end)

    {"<#{type}#{attr}>" <> Enum.join(lis) <> "</#{type}>", rest}
  end

  defp collect_items([], _ind, _type, acc), do: {Enum.reverse(acc), []}

  defp collect_items([l | rest] = lines, ind, type, acc) do
    case list_item(l) do
      {i, ^type, t, _} when i <= ind + 1 ->
        {cont, rest} = take_cont(rest, ind, [])
        collect_items(rest, ind, type, [[t | cont] | acc])

      _ ->
        {Enum.reverse(acc), lines}
    end
  end

  # continuation lines: indented further than the marker, or lazy paragraph lines
  defp take_cont([], _ind, acc), do: {Enum.reverse(acc), []}

  defp take_cont([l | rest] = lines, ind, acc) do
    lead = String.length(l) - String.length(String.trim_leading(l))

    cond do
      String.trim(l) == "" ->
        case rest do
          [n | _] ->
            if indent(n) > ind and String.trim(n) != "",
              do: take_cont(rest, ind, ["" | acc]),
              else: {Enum.reverse(acc), lines}

          [] ->
            {Enum.reverse(acc), rest}
        end

      lead > ind and lead >= 2 ->
        take_cont(rest, ind, [String.slice(l, min(lead, ind + 4)..-1//1) | acc])

      list_item(l) != nil or block_start?(l, rest) ->
        {Enum.reverse(acc), lines}

      acc != [] and hd(acc) == "" ->
        {Enum.reverse(acc), lines}

      true ->
        take_cont(rest, ind, [l | acc])
    end
  end

  defp indent(l), do: String.length(l) - String.length(String.trim_leading(l))

  defp table_start?([a, b | _]),
    do: String.contains?(a, "|") and Regex.match?(~r/^\s*\|?\s*(:-+:?|-+:?)\s*(\|\s*(:-+:?|-+:?)\s*)*\|?\s*$/, b)

  defp table_start?(_), do: false

  # Tables get the ptable shell (PoliankaWeb.Ptable, like the TS hub's tables.enhance_md_tables): scroll box,
  # sticky header, column alignment from the separator row, numeric columns right-aligned with tabular numerals
  # and data-sort values, zebra rows, and a CSS-only "+N more rows" toggle for long tables.
  @md_rows 15
  defp take_table([head, sep | rest]) do
    {body, rest} = Enum.split_while(rest, &(String.contains?(&1, "|") and String.trim(&1) != ""))
    hs = cells(head)
    n = length(hs)
    aligns = sep |> cells() |> Enum.map(&align/1)
    rows = Enum.map(body, fn r -> r |> cells() |> pad_cells(n) end)
    num = numeric_cols(rows, n)
    cls = &col_attrs(Enum.at(aligns, &1), Enum.at(num, &1))
    th = hs |> Enum.with_index() |> Enum.map_join(fn {c, j} -> "<th#{cls.(j)}>#{inline(c)}</th>" end)
    lim = if length(rows) > @md_rows + 2, do: @md_rows, else: 0
    trs = rows |> Enum.with_index() |> Enum.map_join(fn {r, i} -> table_row(r, i, lim, num, cls) end)
    id = "mdt-" <> Integer.to_string(:erlang.phash2({head, body}), 36)
    nr = length(rows)
    {more, cb} = table_more(id, nr, lim)
    foot = ~s(<div class="tfoot"><span class="tinfo">#{nr} row#{if nr != 1, do: "s"}</span></div>)

    {~s(<div class="ptable md" data-ptable="md">#{cb}<div class="tscroll"><table class="data"><thead><tr>#{th}</tr></thead><tbody>#{trs}</tbody></table></div>#{more}#{foot}</div>),
     rest}
  end

  defp plain_cell(s), do: s |> String.replace(~r/[`*_~]/, "") |> String.trim()

  defp numeric_cols(rows, n) do
    for j <- 0..(n - 1)//1 do
      vals = rows |> Enum.map(&plain_cell(Enum.at(&1, j))) |> Enum.reject(&(&1 in ["", "—", "-", "n/a", "NA"]))
      vals != [] and Enum.all?(vals, &PoliankaWeb.Ptable.numeric_cell?/1)
    end
  end

  defp col_attrs("right", _), do: ~s( class="num" style="text-align:right")
  defp col_attrs("center", _), do: ~s( class="ctr" style="text-align:center")
  defp col_attrs("left", _), do: ~s( style="text-align:left")
  defp col_attrs(_, num?), do: if(num?, do: ~s( class="num"), else: "")

  defp table_row(r, i, lim, num, cls) do
    tds =
      r
      |> Enum.with_index()
      |> Enum.map_join(fn {c, j} ->
        ds =
          if Enum.at(num, j),
            do:
              (case PoliankaWeb.Ptable.num_value(plain_cell(c)) do
                 nil -> ""
                 v -> ~s( data-sort="#{v}")
               end),
            else: ""

        "<td#{cls.(j)}#{ds}>#{inline(c)}</td>"
      end)

    if(lim > 0 and i >= lim, do: ~s(<tr class="xrow">), else: "<tr>") <> tds <> "</tr>"
  end

  defp table_more(id, nr, lim) when lim > 0,
    do:
      {~s(<label for="#{id}" class="tmore"><span class="m">+#{nr - lim} more rows</span><span class="l">fewer rows</span></label>),
       ~s(<input type="checkbox" class="tmore-cb" id="#{id}" hidden>)}

  defp table_more(_id, _nr, _lim), do: {"", ""}

  defp align(s) do
    s = String.trim(s)

    case {String.starts_with?(s, ":"), String.ends_with?(s, ":")} do
      {true, true} -> "center"
      {false, true} -> "right"
      {true, false} -> "left"
      _ -> nil
    end
  end

  defp pad_cells(r, n) when length(r) >= n, do: Enum.take(r, n)
  defp pad_cells(r, n), do: r ++ List.duplicate("", n - length(r))

  # split a row on unescaped pipes outside code spans (`a | b` stays one cell; \| is a literal pipe)
  defp cells(row) do
    row = row |> String.trim() |> String.trim_leading("|")

    row =
      if String.ends_with?(row, "|") and not String.ends_with?(row, "\\|"), do: String.slice(row, 0..-2//1), else: row

    split_cells(String.graphemes(row), nil, "", [])
  end

  defp split_cells([], _tick, cur, acc), do: Enum.reverse([String.trim(cur) | acc])
  defp split_cells(["\\", "|" | r], t, cur, acc), do: split_cells(r, t, cur <> "|", acc)
  defp split_cells(["|" | r], nil, cur, acc), do: split_cells(r, nil, "", [String.trim(cur) | acc])

  defp split_cells(["`" | _] = l, t, cur, acc) do
    {ticks, r} = Enum.split_while(l, &(&1 == "`"))
    run = Enum.join(ticks)

    cond do
      t == nil and Enum.join(r) |> String.contains?(run) -> split_cells(r, run, cur <> run, acc)
      t == run -> split_cells(r, nil, cur <> run, acc)
      true -> split_cells(r, t, cur <> run, acc)
    end
  end

  defp split_cells([c | r], t, cur, acc), do: split_cells(r, t, cur <> c, acc)

  # ---- inline ----

  @doc false
  def inline(text) do
    # the control characters below stand for stashed code, anchors and underscores: text may not carry them
    text = String.replace(text, ["\u0000", "\u0001", "\u0002"], "")
    {text, codes} = stash_codes(text)
    {text, anchors} = stash_anchors(text)

    text
    |> no_intraword_underscores()
    |> then(&Regex.replace(~r/\*\*(?=\S)(.+?)(?<=\S)\*\*/s, &1, "<strong>\\1</strong>"))
    |> then(&Regex.replace(~r/(?<![\w])__(?=\S)(.+?)(?<=\S)__(?![\w])/s, &1, "<strong>\\1</strong>"))
    |> then(&Regex.replace(~r/(?<![\*\w])\*(?=[^\s*])(.+?)(?<=[^\s*])\*(?!\*)/s, &1, "<em>\\1</em>"))
    |> then(&Regex.replace(~r/(?<![\w])_(?=\S)(.+?)(?<=\S)_(?![\w])/s, &1, "<em>\\1</em>"))
    |> then(&Regex.replace(~r/~~(?=\S)(.+?)(?<=\S)~~/s, &1, "<del>\\1</del>"))
    |> then(fn t ->
      Regex.replace(~r/\x{0}(\d+)\x{0}/u, t, fn _, i ->
        "<code>" <> esc(Enum.at(codes, String.to_integer(i))) <> "</code>"
      end)
    end)
    |> then(&Regex.replace(~r/\x{2}(\d+)\x{2}/u, &1, fn _, i -> Enum.at(anchors, String.to_integer(i)) end))
    |> String.replace("\u0001", "_")
  end

  # code spans first: pull them out so nothing inside is interpreted
  defp stash_codes(text) do
    Regex.split(~r/(`+)(.+?)\1/s, text, include_captures: true)
    |> Enum.reduce({[], []}, fn part, {out, codes} ->
      case Regex.run(~r/^(`+)(.+?)\1$/s, part) do
        [_, _, c] -> {["\u0000#{length(codes)}\u0000" | out], codes ++ [c]}
        _ -> {[part | out], codes}
      end
    end)
    |> then(fn {out, codes} -> {out |> Enum.reverse() |> Enum.join(), codes} end)
  end

  # links next: stash each anchor so emphasis can wrap it but never reach inside its href
  defp stash_anchors(text) do
    text
    |> esc()
    |> links()
    |> then(&Regex.split(~r/<a\s[^>]*>.*?<\/a>/s, &1, include_captures: true))
    |> Enum.reduce({[], []}, fn part, {out, as} ->
      if String.starts_with?(part, "<a "),
        do: {["\u0002#{length(as)}\u0002" | out], as ++ [part]},
        else: {[part | out], as}
    end)
    |> then(fn {out, as} -> {out |> Enum.reverse() |> Enum.join(), as} end)
  end

  # H19 (TS mdunder.py): an `_`/`__` run between path-ish characters (src/pkg/__init__.py, snake_case)
  # and a bare dunder (__init__, __name__) stay literal text, never emphasis.
  defp no_intraword_underscores(t) do
    t
    |> then(&Regex.replace(~r/__[A-Za-z][A-Za-z0-9_]*__/, &1, fn m -> String.replace(m, "_", "\u0001") end))
    |> then(&Regex.replace(~r/(?<=[\w\/.\\~-])_+(?=[\w\/.\\~-])/, &1, fn m -> String.replace(m, "_", "\u0001") end))
  end

  # hub blobs render as the cached 480 px WebP thumbnail; the link still opens the original
  defp thumb_src(src) do
    if Regex.match?(~r/^\/blob\/[0-9a-f]{64}$/, src), do: src <> "/d/thumb480", else: src
  end

  # images a session can show: hub blobs, hub static files, web urls. Other paths (a file on the
  # agent's machine) stay a link-like chip: the hub never serves arbitrary local files.
  defp images(t) do
    Regex.replace(~r/!\[([^\]\n]*)\]\(([^\s)]+)\)/, t, fn whole, alt, src ->
      cond do
        Regex.match?(~r/^(https?:\/\/|\/blob\/|\/static\/)/, src) ->
          ~s(<a class="md-imgl" href="#{src}" target="_blank" rel="noopener noreferrer"><img class="md-img" src="#{thumb_src(src)}" alt="#{alt}" loading="lazy" decoding="async"></a>)

        String.starts_with?(src, "/") or String.starts_with?(src, "./") ->
          ~s(<span class="md-imgpath" title="image on the agent's machine">🖼 #{if alt != "", do: alt <> " · "}#{src}</span>)

        true ->
          whole
      end
    end)
  end

  defp links(t) do
    t = images(t)

    t =
      Regex.replace(~r/\[([^\]\n]+)\]\(((?:https?:\/\/|mailto:|\/)[^\s)]+)\)/, t, fn _, label, href ->
        ~s(<a href="#{href}" target="_blank" rel="noopener noreferrer">#{label}</a>)
      end)

    # bare urls (not already inside an href / anchor)
    Regex.replace(~r/(?<!["=>\/])\bhttps?:\/\/[^\s<]+[^\s<.,;:!?)\]'"*_~]/, t, fn url ->
      ~s(<a href="#{url}" target="_blank" rel="noopener noreferrer">#{url}</a>)
    end)
  end

  defp esc(s), do: s |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
