defmodule PoliankaWeb.FullViewController do
  @moduledoc """
  Full views the transcript links to:

    * `GET /frag/toolcall/:nid/*eid` — one tool call with all of its args and output, uncapped (TS
      web/toolfull.py). `?cap=1` is accepted and ignored: the transcript already renders the capped card.
      `?full=1` when the workstation cut the args (`args_cut`): the hub first asks it for that entry uncut
      (`transcript_pull{entry, full}`, stored by the topic) and renders that; when the pull fails the card says why.
    * `GET /md/:sha` — a markdown blob as a readable page with a table of contents (TS routes.py md_page).
    * `GET /frag/md/:sha` — the same markdown rendered as a bare fragment, for a card's folded .md block.
  """
  use Phoenix.Controller, formats: [:html]
  import Bitwise, only: [<<<: 2]
  import Phoenix.HTML, only: [html_escape: 1, safe_to_string: 1]
  alias Polianka.Blobs
  alias PoliankaWeb.{Read, SessionLive.Components, SessionLive.Md}

  @hex ~r/\A[0-9a-f]{64}\z/
  @max_md 8_000_000

  def toolcall(conn, %{"nid" => nid, "eid" => eid} = p) do
    eid = Enum.join(List.wrap(eid), "/")

    case Read.tool_call(nid, eid) do
      {:ok, e, res} ->
        {e, note} =
          if p["full"] in ["1", "true"] and get_in(e, ["body", "tool", "args_cut"]),
            do: full(nid, eid, e),
            else: {e, nil}

        conn |> put_resp_content_type("text/html") |> send_resp(200, tool_html(e, res, note))

      _ ->
        send_resp(conn, 404, "no such tool call")
    end
  end

  # TS toolfull.fetch_full: pull the one entry uncut; the stored row (or the pulled entry itself) replaces the cut one
  defp full(nid, eid, e) do
    case PoliankaWeb.HostPull.run(nid, "transcript_pull", %{
           "since" => nil,
           "entry" => eid,
           "full" => true,
           "max_bytes" => 4 <<< 20
         }) do
      {:ok, data} ->
        pulled = Enum.find(List.wrap(data["entries"]), &(is_map(&1) and to_string(&1["id"] || &1["entry_id"]) == eid))

        stored =
          case Read.tool_call(nid, eid) do
            {:ok, e2, _} -> e2
            _ -> e
          end

        cond do
          !get_in(stored, ["body", "tool", "args_cut"]) -> {stored, nil}
          is_map(pulled) and is_map(pulled["tool"]) and !pulled["tool"]["args_cut"] -> {Map.put(e, "body", pulled), nil}
          true -> {stored, "the workstation has no uncut copy"}
        end

      {:error, why} ->
        {e, why}
    end
  end

  @doc false
  def tool_html(e, res, note \\ nil) do
    tool = get_in(e, ["body", "tool"]) || %{}
    args = tool["args"]
    rt = (res && get_in(res, ["body", "text"])) || ""
    err = res && get_in(res, ["body", "tool", "is_error"])

    args_s =
      cond do
        is_map(args) -> Components.pretty_args(args)
        is_binary(args) -> args
        true -> to_string(tool["args_summary"] || get_in(e, ["body", "text"]) || "")
      end

    cut =
      if tool["args_cut"],
        do:
          ~s(<div class="tcnote small muted">Only part of it is on the hub: #{esc(note || "the workstation cut long args")}. <a href="?full=1" data-tc-full>Load it whole</a></div>),
        else: ""

    out =
      cond do
        res == nil -> ~s(<div class="small muted">no result yet</div>)
        true -> ~s(<pre class="tres">#{esc(rt)}</pre>)
      end

    ~s(<div class="entry tool full #{if err, do: "err", else: "ok"}" data-call="#{esc(tool["call_id"] || "")}">) <>
      ~s(<div class="tname">#{esc(tool["name"] || "tool")}</div><div class="targv">#{cut}<pre class="targs-full">#{esc(args_s)}</pre></div>#{out}</div>)
  end

  def md(conn, %{"sha" => sha}) do
    store = Polianka.Config.get(:test_blob_store)

    with true <- Regex.match?(@hex, sha),
         {:ok, bytes} when byte_size(bytes) <= @max_md <- fetch(sha, store),
         true <- String.valid?(bytes) do
      conn |> put_resp_content_type("text/html") |> send_resp(200, md_page(sha, bytes))
    else
      _ -> send_resp(conn, 404, "not uploaded yet")
    end
  catch
    :exit, _ -> send_resp(conn, 404, "not uploaded yet")
  end

  @doc "`GET /frag/md/:sha`: the rendered markdown alone, for a folded .md block on a card (loaded when opened)."
  def md_frag(conn, %{"sha" => sha}) do
    store = Polianka.Config.get(:test_blob_store)

    with true <- Regex.match?(@hex, sha),
         {:ok, bytes} when byte_size(bytes) <= @max_md <- fetch(sha, store),
         true <- String.valid?(bytes) do
      conn |> put_resp_content_type("text/html") |> send_resp(200, Md.render(bytes))
    else
      _ -> send_resp(conn, 404, "not uploaded yet")
    end
  catch
    :exit, _ -> send_resp(conn, 404, "not uploaded yet")
  end

  # local bytes, else the lazy fetch from the reporting edge (a fold opened on a not-yet-uploaded blob)
  defp fetch(sha, store) do
    case Blobs.get(sha, store: store) do
      {:ok, _} = ok -> ok
      _ -> PoliankaWeb.BlobController.get_or_fetch(sha)
    end
  end

  @text_cap 400_000
  @doc """
  `GET /frag/text/:sha?name=`: a text attachment rendered for a card's fold. Markdown renders,
  CSV/TSV becomes a table (first 300 rows), JSON is pretty-printed, HTML shows in a sandboxed
  frame (no scripts, no same-origin), anything else is monospace text. Binary is a 415.
  """
  def text_frag(conn, %{"sha" => sha}) do
    p = Map.merge(Plug.Conn.fetch_query_params(conn).query_params, %{"sha" => sha})
    store = Polianka.Config.get(:test_blob_store)

    with true <- Regex.match?(@hex, sha),
         {:ok, bytes} <- fetch(sha, store) do
      cut = byte_size(bytes) > @text_cap

      head =
        if cut,
          do:
            bytes |> binary_part(0, @text_cap) |> String.chunk(:valid) |> Enum.filter(&String.valid?/1) |> Enum.join(),
          else: bytes

      if String.valid?(head) and not String.contains?(binary_part(head, 0, min(byte_size(head), 8192)), <<0>>) do
        html =
          text_html(head, to_string(p["name"]), p["mime"]) <>
            if(cut, do: ~s(<p class="small muted">… cut at 400 KB, download for the rest</p>), else: "")

        conn |> put_resp_content_type("text/html") |> send_resp(200, html)
      else
        send_resp(conn, 415, "binary file")
      end
    else
      _ -> send_resp(conn, 404, "not uploaded yet")
    end
  catch
    :exit, _ -> send_resp(conn, 404, "not uploaded yet")
  end

  @local_max 4_000_000

  @doc """
  `GET /frag/local/:nid?path=&name=`: a text or markdown attachment posted without bytes, read from the file
  it names on this machine (only a path the node itself attached, see `PoliankaWeb.LocalFile`). Same rendering as `text_frag`.
  """
  def local_frag(conn, %{"nid" => nid}) do
    query = Plug.Conn.fetch_query_params(conn).query_params
    path = to_string(query["path"])
    name = to_string(query["name"] || Path.basename(path))

    with {:ok, file} <- PoliankaWeb.LocalFile.resolve(nid, path),
         {:ok, %{size: size}} when size <= @local_max <- File.stat(file),
         {:ok, bytes} <- File.read(file),
         head = if(size > @text_cap, do: cut_utf8(bytes), else: bytes),
         true <- String.valid?(head) and not String.contains?(binary_part(head, 0, min(byte_size(head), 8192)), <<0>>) do
      html =
        text_html(head, name) <>
          if(size > @text_cap, do: ~s(<p class="small muted">… cut at 400 KB</p>), else: "")

      conn |> put_resp_content_type("text/html") |> send_resp(200, html)
    else
      _ -> send_resp(conn, 404, "not available")
    end
  catch
    :exit, _ -> send_resp(conn, 404, "not available")
  end

  defp cut_utf8(bytes),
    do: bytes |> binary_part(0, @text_cap) |> String.chunk(:valid) |> Enum.filter(&String.valid?/1) |> Enum.join()

  @doc "How a text attachment reads in a card: :md | :csv | :tsv | :json | :html | :code."
  def text_kind(name, mime \\ nil) do
    m = String.downcase(to_string(mime))

    case String.downcase(Path.extname(to_string(name))) do
      e when e in [".md", ".markdown"] ->
        :md

      ".csv" ->
        :csv

      ".tsv" ->
        :tsv

      e when e in [".json", ".jsonl"] ->
        :json

      e when e in [".html", ".htm"] ->
        :html

      _ ->
        cond do
          m in ["text/markdown", "text/x-markdown"] -> :md
          m == "text/csv" -> :csv
          m == "application/json" -> :json
          m == "text/html" -> :html
          true -> :code
        end
    end
  end

  @doc false
  def text_html(text, name, mime \\ nil) do
    case text_kind(name, mime) do
      :md -> Md.render(text)
      :csv -> table_html(text, ",")
      :tsv -> table_html(text, "\t")
      :json -> ~s(<pre class="txt-pre">#{esc(pretty_json(text))}</pre>)
      :html -> ~s(<iframe class="txt-html" sandbox="" referrerpolicy="no-referrer" srcdoc="#{esc(text)}"></iframe>)
      :code -> ~s(<pre class="txt-pre">#{esc(text)}</pre>)
    end
  end

  defp pretty_json(text) do
    case JSON.decode(text) do
      {:ok, v} -> pj(v, 0)
      _ -> text
    end
  end

  defp pj(m, _) when is_map(m) and map_size(m) == 0, do: "{}"
  defp pj([], _), do: "[]"

  defp pj(m, d) when is_map(m) do
    pad = String.duplicate("  ", d + 1)

    body =
      m
      |> Enum.sort()
      |> Enum.map_join(",\n", fn {k, v} -> pad <> JSON.encode!(to_string(k)) <> ": " <> pj(v, d + 1) end)

    "{\n" <> body <> "\n" <> String.duplicate("  ", d) <> "}"
  end

  defp pj(l, d) when is_list(l) do
    pad = String.duplicate("  ", d + 1)
    "[\n" <> Enum.map_join(l, ",\n", &(pad <> pj(&1, d + 1))) <> "\n" <> String.duplicate("  ", d) <> "]"
  end

  defp pj(v, _), do: JSON.encode!(v)

  @max_rows 300
  defp table_html(text, sep) do
    rows = text |> String.split(~r/\r?\n/) |> Enum.reject(&(&1 == "")) |> Enum.map(&split_row(&1, sep))
    {shown, more} = Enum.split(rows, @max_rows + 1)

    case shown do
      [] ->
        ~s(<p class="small muted">empty table</p>)

      [h | body] ->
        th = Enum.map_join(h, "", &"<th>#{esc(&1)}</th>")
        tr = Enum.map_join(body, "", fn r -> "<tr>" <> Enum.map_join(r, "", &"<td>#{esc(&1)}</td>") <> "</tr>" end)

        ~s(<div class="txt-tbl"><table class="data"><thead><tr>#{th}</tr></thead><tbody>#{tr}</tbody></table></div>) <>
          if(more != [], do: ~s(<p class="small muted">+#{length(more)} more rows</p>), else: "")
    end
  end

  # one CSV/TSV line; quotes handled for the simple "a,""b"",c" case
  defp split_row(line, "\t"), do: String.split(line, "\t")

  defp split_row(line, sep) do
    if String.contains?(line, "\""),
      do: csv_cells(String.graphemes(line), sep, "", [], false),
      else: String.split(line, sep)
  end

  defp csv_cells([], _sep, cur, acc, _q), do: Enum.reverse([cur | acc])
  defp csv_cells(["\"", "\"" | t], sep, cur, acc, true), do: csv_cells(t, sep, cur <> "\"", acc, true)
  defp csv_cells(["\"" | t], sep, cur, acc, q), do: csv_cells(t, sep, cur, acc, not q)
  defp csv_cells([c | t], sep, cur, acc, false) when c == sep, do: csv_cells(t, sep, "", [cur | acc], false)
  defp csv_cells([c | t], sep, cur, acc, q), do: csv_cells(t, sep, cur <> c, acc, q)

  @doc false
  def md_page(sha, src) do
    toc = toc(src)

    title =
      case toc do
        [{1, t, _} | _] -> t
        _ -> "markdown"
      end

    words = src |> String.split() |> length()
    body = Md.render(src) |> anchor(toc)

    toc_html =
      if length(toc) > 1,
        do:
          ~s(<nav class="mdpage-toc noprint"><ol>) <>
            Enum.map_join(toc, "", fn {l, t, id} -> ~s(<li class="l#{l}"><a href="##{id}">#{esc(t)}</a></li>) end) <>
            "</ol></nav>",
        else: ""

    """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>#{esc(title)}</title><link rel="stylesheet" href="#{PoliankaWeb.Assets.url("core.css")}"></head>
    <body class="mdpage"><div class="mdpage-bar mdx-bar-flat noprint"><a class="mbtn" href="javascript:history.back()">← back</a> <a class="mbtn" href="/blob/#{sha}" download="#{String.slice(sha, 0, 12)}.md">↓ .md</a> <button type="button" class="mbtn" onclick="print()">Print</button> <span class="small muted">#{words} words</span></div>
    #{toc_html}<article class="md mdpage-body">#{body}</article></body></html>
    """
  end

  # headings outside fenced code: {level, text, slug}
  defp toc(src) do
    {acc, _, _} =
      src
      |> String.split("\n")
      |> Enum.reduce({[], false, %{}}, fn line, {acc, fence, seen} ->
        cond do
          String.match?(line, ~r/^\s*(```|~~~)/) ->
            {acc, !fence, seen}

          fence ->
            {acc, fence, seen}

          m = Regex.run(~r/^(#{"#"}{1,3})\s+(.+?)\s*#*\s*$/, line) ->
            [_, h, t] = m
            base = t |> String.downcase() |> String.replace(~r/[^a-z0-9]+/u, "-") |> String.trim("-")
            base = if base == "", do: "h", else: base
            n = Map.get(seen, base, 0)
            id = if n == 0, do: base, else: "#{base}-#{n}"
            {[{String.length(h), t, id} | acc], fence, Map.put(seen, base, n + 1)}

          true ->
            {acc, fence, seen}
        end
      end)

    Enum.reverse(acc)
  end

  # give the rendered <hN> tags ids in document order
  defp anchor(html, toc) do
    {out, _} =
      Regex.split(~r/<h([1-3])(?=[ >])/, html, include_captures: true)
      |> Enum.reduce({[], toc}, fn part, {acc, ids} ->
        case {Regex.run(~r/\A<h([1-3])\z/, part), ids} do
          {[_, _], [{_, _, id} | rest]} -> {[part <> ~s( id="#{id}") | acc], rest}
          _ -> {[part | acc], ids}
        end
      end)

    out |> Enum.reverse() |> Enum.join()
  end

  defp esc(s), do: s |> to_string() |> html_escape() |> safe_to_string()
end
