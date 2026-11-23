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
  alias Polianka.{Blobs, EventStore}
  alias PoliankaWeb.{Read, SessionLive.Components, SessionLive.Md}

  @hex ~r/\A[0-9a-f]{64}\z/
  @max_md 8_000_000

  def toolcall(conn, %{"nid" => nid, "eid" => eid} = p) do
    eid = Enum.join(List.wrap(eid), "/")

    case Read.tool_call(nid, eid) do
      {:ok, e, res} ->
        {e, note} = if p["full"] in ["1", "true"] and get_in(e, ["body", "tool", "args_cut"]), do: full(nid, eid, e), else: {e, nil}
        conn |> put_resp_content_type("text/html") |> send_resp(200, tool_html(e, res, note))

      _ ->
        send_resp(conn, 404, "no such tool call")
    end
  end

  # TS toolfull.fetch_full: pull the one entry uncut; the stored row (or the pulled entry itself) replaces the cut one
  defp full(nid, eid, e) do
    case PoliankaWeb.HostPull.run(nid, "transcript_pull", %{"since" => nil, "entry" => eid, "full" => true, "max_bytes" => 4 <<< 20}) do
      {:ok, data} ->
        pulled = Enum.find(List.wrap(data["entries"]), &(is_map(&1) and to_string(&1["id"] || &1["entry_id"]) == eid))
        stored = case Read.tool_call(nid, eid) do {:ok, e2, _} -> e2; _ -> e end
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

    cut = if tool["args_cut"], do: ~s(<div class="tcnote small muted">Only part of it is on the hub: #{esc(note || "the workstation cut long args")}. <a href="?full=1" data-tc-full>Load it whole</a></div>), else: ""

    out =
      cond do
        res == nil -> ~s(<div class="small muted">no result yet</div>)
        true -> ~s(<pre class="tres">#{esc(rt)}</pre>)
      end

    ~s(<div class="entry tool full #{if err, do: "err", else: "ok"}" data-call="#{esc(tool["call_id"] || "")}">) <>
      ~s(<div class="tname">#{esc(tool["name"] || "tool")}</div><div class="targv">#{cut}<pre class="targs-full">#{esc(args_s)}</pre></div>#{out}</div>)
  end

  def md(conn, %{"sha" => sha}) do
    store = Application.get_env(:polianka, :blob_store, EventStore)

    with true <- Regex.match?(@hex, sha),
         {:ok, bytes} when byte_size(bytes) <= @max_md <- Blobs.get(sha, store: store),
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
    store = Application.get_env(:polianka, :blob_store, EventStore)

    with true <- Regex.match?(@hex, sha),
         {:ok, bytes} when byte_size(bytes) <= @max_md <- Blobs.get(sha, store: store),
         true <- String.valid?(bytes) do
      conn |> put_resp_content_type("text/html") |> send_resp(200, Md.render(bytes))
    else
      _ -> send_resp(conn, 404, "not uploaded yet")
    end
  catch
    :exit, _ -> send_resp(conn, 404, "not uploaded yet")
  end

  @doc false
  def md_page(sha, src) do
    toc = toc(src)
    title = case toc do
      [{1, t, _} | _] -> t
      _ -> "markdown"
    end

    words = src |> String.split() |> length()
    body = Md.render(src) |> anchor(toc)

    toc_html =
      if length(toc) > 1,
        do: ~s(<nav class="mdpage-toc noprint"><ol>) <> Enum.map_join(toc, "", fn {l, t, id} -> ~s(<li class="l#{l}"><a href="##{id}">#{esc(t)}</a></li>) end) <> "</ol></nav>",
        else: ""

    """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>#{esc(title)}</title><link rel="stylesheet" href="/assets/app.css"></head>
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
          String.match?(line, ~r/^\s*(```|~~~)/) -> {acc, !fence, seen}
          fence -> {acc, fence, seen}
          m = Regex.run(~r/^(#{"#"}{1,3})\s+(.+?)\s*#*\s*$/, line) ->
            [_, h, t] = m
            base = t |> String.downcase() |> String.replace(~r/[^a-z0-9]+/u, "-") |> String.trim("-")
            base = if base == "", do: "h", else: base
            n = Map.get(seen, base, 0)
            id = if n == 0, do: base, else: "#{base}-#{n}"
            {[{String.length(h), t, id} | acc], fence, Map.put(seen, base, n + 1)}
          true -> {acc, fence, seen}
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
