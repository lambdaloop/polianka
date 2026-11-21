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
        [_, fence, lang] = m
        {code, rest} = take_fence(rest, String.first(fence), String.length(fence), [])
        cls = if lang != "", do: ~s( class="language-#{esc(lang)}"), else: ""
        blocks(rest, [~s(<pre><code#{cls}>#{esc(Enum.join(code, "\n"))}</code></pre>) | acc])

      m = Regex.run(~r/^\s{0,3}(\#{1,6})\s+(.*?)\s*#*\s*$/, line) ->
        [_, h, t] = m
        n = String.length(h)
        blocks(rest, ["<h#{n}>#{inline(t)}</h#{n}>" | acc])

      Regex.match?(~r/^\s{0,3}([-*_])(\s*\1){2,}\s*$/, line) ->
        blocks(rest, ["<hr>" | acc])

      Regex.match?(~r/^\s{0,3}>/, line) ->
        {q, rest} = Enum.split_while(lines, &Regex.match?(~r/^\s{0,3}>/, &1))
        inner = Enum.map(q, &Regex.replace(~r/^\s{0,3}>\s?/, &1, ""))
        body = inner |> blocks([]) |> Enum.reverse() |> Enum.join("\n")
        blocks(rest, ["<blockquote>#{body}</blockquote>" | acc])

      list_item(line) ->
        {html, rest} = take_list(lines)
        blocks(rest, [html | acc])

      table_start?(lines) ->
        {html, rest} = take_table(lines)
        blocks(rest, [html | acc])

      true ->
        {para, rest} = take_para(lines, [])
        blocks(rest, ["<p>" <> (para |> Enum.map(&inline(String.trim(&1))) |> Enum.join("<br>\n")) <> "</p>" | acc])
    end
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
          [n | _] -> if indent(n) > ind and String.trim(n) != "", do: take_cont(rest, ind, ["" | acc]), else: {Enum.reverse(acc), lines}
          [] -> {Enum.reverse(acc), rest}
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
    do: String.contains?(a, "|") and Regex.match?(~r/^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$/, b)

  defp table_start?(_), do: false

  defp take_table([head, _sep | rest]) do
    {body, rest} = Enum.split_while(rest, &(String.contains?(&1, "|") and String.trim(&1) != ""))
    th = cells(head) |> Enum.map(&"<th>#{inline(&1)}</th>") |> Enum.join()
    trs = Enum.map(body, fn r -> "<tr>" <> (cells(r) |> Enum.map(&"<td>#{inline(&1)}</td>") |> Enum.join()) <> "</tr>" end)
    {~s(<div class="tblwrap"><table><thead><tr>#{th}</tr></thead><tbody>#{Enum.join(trs)}</tbody></table></div>), rest}
  end

  defp cells(row) do
    row |> String.trim() |> String.trim_leading("|") |> String.trim_trailing("|") |> String.split("|") |> Enum.map(&String.trim/1)
  end

  # ---- inline ----

  @doc false
  def inline(text) do
    # code spans first: pull them out so nothing inside is interpreted
    {text, codes} =
      Regex.split(~r/(`+)(.+?)\1/s, text, include_captures: true)
      |> Enum.reduce({[], []}, fn part, {out, codes} ->
        case Regex.run(~r/^(`+)(.+?)\1$/s, part) do
          [_, _, c] -> {["\u0000#{length(codes)}\u0000" | out], codes ++ [c]}
          _ -> {[part | out], codes}
        end
      end)
      |> then(fn {out, codes} -> {out |> Enum.reverse() |> Enum.join(), codes} end)

    text
    |> esc()
    |> links()
    |> then(&Regex.replace(~r/\*\*(?=\S)(.+?)(?<=\S)\*\*/s, &1, "<strong>\\1</strong>"))
    |> then(&Regex.replace(~r/(?<![\w])__(?=\S)(.+?)(?<=\S)__(?![\w])/s, &1, "<strong>\\1</strong>"))
    |> then(&Regex.replace(~r/(?<![\*\w])\*(?=[^\s*])(.+?)(?<=[^\s*])\*(?!\*)/s, &1, "<em>\\1</em>"))
    |> then(&Regex.replace(~r/(?<![\w])_(?=\S)(.+?)(?<=\S)_(?![\w])/s, &1, "<em>\\1</em>"))
    |> then(&Regex.replace(~r/~~(?=\S)(.+?)(?<=\S)~~/s, &1, "<del>\\1</del>"))
    |> then(fn t ->
      Regex.replace(~r/\x{0}(\d+)\x{0}/u, t, fn _, i -> "<code>" <> esc(Enum.at(codes, String.to_integer(i))) <> "</code>" end)
    end)
  end

  defp links(t) do
    t =
      Regex.replace(~r/\[([^\]\n]+)\]\(((?:https?:\/\/|mailto:|\/)[^\s)]+)\)/, t, fn _, label, href ->
        ~s(<a href="#{href}" target="_blank" rel="noopener noreferrer">#{label}</a>)
      end)

    # bare urls (not already inside an href / anchor)
    Regex.replace(~r/(?<!["=>\/])\bhttps?:\/\/[^\s<]+[^\s<.,;:!?)\]'"]/, t, fn url ->
      ~s(<a href="#{url}" target="_blank" rel="noopener noreferrer">#{url}</a>)
    end)
  end

  defp esc(s), do: s |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
