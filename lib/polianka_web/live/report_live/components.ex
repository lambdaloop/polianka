defmodule PoliankaWeb.ReportLive.Components do
  @moduledoc "Report page pieces (port of _report_body.html, _feed_card.html, _report_claim.html, _report_chat.html)."
  use Phoenix.Component
  alias PoliankaWeb.ReportLive.Model
  alias PoliankaWeb.SessionLive.Md

  @mon ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  def hm(s), do: sl(s, 11, 5)
  def md_hm(s), do: s |> sl(5, 11) |> String.replace("T", " ")
  defp sl(nil, _, _), do: ""
  defp sl(s, a, n), do: String.slice(to_string(s), a, n)

  def daylabel(at) do
    with {m, _} <- Integer.parse(sl(at, 5, 2)), {d, _} <- Integer.parse(sl(at, 8, 2)), true <- m in 1..12 do
      "#{Enum.at(@mon, m - 1)} #{d}"
    else
      _ -> ""
    end
  end

  def miss_js,
    do:
      "var h=this.closest('a.lb')||this,s=document.createElement('span');s.className='f-miss'+(h.classList.contains('pinimg')?' pinimg':'');s.setAttribute('role','img');s.setAttribute('data-src',this.getAttribute('src')||'');s.textContent='figure unavailable';h.replaceWith(s)"

  def plural(n, w), do: "#{n} #{w}#{if n != 1, do: "s"}"

  def lvl(%{kind: "result", key: k}), do: if(k, do: "Key result", else: "Result")
  def lvl(%{kind: "report"}), do: "Report"
  def lvl(it), do: %{"plan" => "Plan", "scope_change" => "Scope change"}[it.level] || ""
  def lc(%{kind: "result"}), do: "res"
  def lc(%{kind: "report"}), do: "rep"
  def lc(it), do: %{"plan" => "plan", "scope_change" => "plan"}[it.level] || ""

  def pass(_it, "all"), do: true
  def pass(it, "new"), do: it.new
  def pass(it, "res"), do: it.kind == "result"
  def pass(it, "fig"), do: it.figures != []
  def pass(_, _), do: true

  @doc "Feed layout (feed.js apply): [{item, card_on, tile_on, fday}] plus tail count."
  def layout(feed, view, filter, cap) do
    capn =
      if cap == "all",
        do: :infinity,
        else:
          (case Integer.parse(to_string(cap)) do
             {n, ""} when n >= 0 -> n
             _ -> 8
           end)

    {rows, {_, _, tail, any}} =
      Enum.map_reduce(feed, {0, nil, 0, 0}, fn it, {rank, prev, tail, any} ->
        ok = pass(it, filter)
        as_card = ok and view != "sheet" and (capn == :infinity or rank < capn)
        as_tile = ok and not as_card
        day = sl(it.at, 0, 10)
        fday = as_card and day != prev

        {{it, as_card, as_tile, fday},
         {rank + if(ok, do: 1, else: 0), if(as_card, do: day, else: prev), tail + if(as_tile, do: 1, else: 0),
          any + if(ok, do: 1, else: 0)}}
      end)

    {rows, tail, any}
  end

  # ---- image link

  attr :it, :map, required: true

  # Popup figures (Lili 01:23): one left-to-right row of small thumbnails, images then videos; a tap opens the
  # zoom lightbox (lightbox.js) on the whole row, with ‹ › / arrow keys / swipe and an "i / n" count.
  def carousel(assigns) do
    ~H"""
    <div class="p-car">
    <a :for={a <- @it.imgs} class="pc-t" data-lightbox href={"/blob/#{a["blob"]}/d/view1600"} data-full={"/blob/#{a["blob"]}"} data-caption={a["caption"] || @it[:takeaway]} target="_blank" title={a["caption"]}><img onerror={miss_js()} loading="lazy" decoding="async" src={"/blob/#{a["blob"]}/d/thumb480"} alt={a["caption"] || @it[:takeaway]} /></a>
    <a :for={a <- @it.vids} class="pc-t pc-v" data-lightbox data-video={"/blob/#{a["blob"]}/d/stream"} href={"/blob/#{a["blob"]}"} data-caption={a["caption"] || @it[:takeaway]} target="_blank" title={a["caption"]}><video preload="none" muted playsinline poster={"/blob/#{a["blob"]}/d/poster"} src={"/blob/#{a["blob"]}/d/stream"} tabindex="-1"></video><span class="play" aria-hidden="true">▶</span></a>
    </div>
    <p :if={length(@it.imgs) + length(@it.vids) > 1} class="pc-n small muted">{length(@it.imgs) + length(@it.vids)} figures · tap to zoom</p>
    """
  end

  attr :a, :map, required: true
  attr :it, :map, required: true
  attr :cls, :string, default: ""
  attr :eager, :boolean, default: false

  def img(assigns) do
    ~H"""
    <a class="lb" data-lightbox href={"/blob/#{@a["blob"]}/d/view1600"} data-full={"/blob/#{@a["blob"]}"} data-caption={@a["caption"] || @it.takeaway} target="_blank"><img onerror={miss_js()} class={@cls} loading={if @eager, do: "eager", else: "lazy"} decoding="async" src={"/blob/#{@a["blob"]}/d/#{if @cls in ["f-himg", "p-img"], do: "view1600", else: "thumb480"}"} alt={@a["caption"] || @it.takeaway} /></a>
    """
  end

  attr :list, :list, required: true
  attr :it, :map, required: true

  def extras(assigns) do
    ~H"""
    <span :if={@list != []} class="f-xfigs"><%= for a <- @list do %><.img :if={a["fig"] != "video"} a={a} it={@it} /><a :if={a["fig"] == "video"} class="att" href={"/blob/#{a["blob"]}"} target="_blank">▶ {a["caption"] || "video"}</a><% end %></span>
    """
  end

  # ---- inline table, metrics, documents

  attr :it, :map, required: true

  @doc "The first table of a feed card, inline and short (5 rows, then +N more rows); the popup shows all tables."
  def ftab(assigns) do
    ~H"""
    <div :if={@it.tables != []} class="f-tab" data-no-pop><PoliankaWeb.Ptable.ptable t={hd(@it.tables)} id={"ft-#{@it.id}"} limit={5} /></div>
    """
  end

  attr :it, :map, required: true

  def mets(assigns) do
    ~H"""
    <div :if={(@it[:metrics] || []) != []} class="f-mets"><span :for={m <- @it.metrics} class="f-met"><span class="mn">{m.name}</span> <b>{m.text}</b><span :if={m.arrow} class="ma" title={if m.arrow == "↑", do: "higher is better", else: "lower is better"}>{m.arrow}</span></span></div>
    """
  end

  attr :a, :map, required: true
  attr :key, :string, default: ""
  attr :solo, :boolean, default: false

  @doc "An attachment that is neither a figure nor a table: markdown and text open as a readable page, others download."
  def doc(assigns) do
    a = assigns.a
    name = doc_name(a)
    sha = bare(a["blob"])

    assigns =
      assign(assigns,
        name: name,
        sha: sha,
        text: text_doc?(a, name),
        size: size(a["bytes"]),
        icon:
          cond do
            a["kind"] == "markdown" -> "📄"
            a["kind"] == "diff" -> "±"
            text_doc?(a, name) -> "🗒"
            true -> "📎"
          end
      )

    cond do
      vega?(a) and sha -> vega(assigns)
      sha && md?(a, name) -> md_fold(assigns)
      sha && text_doc?(a, name) -> md_fold(assign(assigns, src: "/frag/text/#{sha}?name=#{URI.encode_www_form(name)}"))
      is_nil(sha) && local_doc?(a, name) -> md_fold(assign(assigns, src: local_src(a, name)))
      true -> doc_link(assigns)
    end
  end

  defp vega(assigns) do
    ~H"""
    <div class="f-vega" id={"vega-#{@sha}"} phx-update="ignore" data-vega={"/blob/#{@sha}"} title={@a["caption"] || @name}></div>
    """
  end

  defp md?(a, name), do: a["kind"] == "markdown" or String.downcase(Path.extname(name)) in [".md", ".markdown"]

  # a blob-less markdown or text file, read from the path its node posted (legacy posts, see PoliankaWeb.LocalFile)
  defp local_doc?(a, name),
    do: is_binary(a["node"]) && is_binary(a["local_path"]) && (md?(a, name) || text_doc?(a, name))

  defp local_src(a, name),
    do: "/frag/local/#{a["node"]}?" <> URI.encode_query(%{"path" => a["local_path"], "name" => name})

  @doc "A markdown attachment as a collapsed fold titled by its # heading; the text loads when opened (`/frag/md/:sha`)."
  def md_fold(assigns) do
    meta = assigns.a["meta"] || %{}
    title = one_line(meta["title"]) || one_line(assigns.a["caption"]) || Path.rootname(assigns.name)
    words = meta["words"]

    src = assigns[:src] || "/frag/md/#{assigns.sha}"
    # a card's only attachment, when short, reads inline as its body (opened at render; the fold loads it)
    open = assigns[:solo] == true and inline_size?(assigns.a)

    assigns =
      assign(assigns,
        title: title,
        words: is_integer(words) && words > 0 && words,
        preview: one_line(meta["preview"]),
        fid:
          "mdx-#{assigns.key}-#{if(assigns.sha, do: String.slice(assigns.sha, 0, 12), else: Integer.to_string(:erlang.phash2(src)))}",
        src: src,
        open: open,
        page:
          cond do
            assigns[:src] && is_nil(assigns.sha) -> src
            assigns[:src] -> "/blob/#{assigns.sha}/d/text?name=#{URI.encode_www_form(assigns.name)}"
            true -> "/md/#{assigns.sha}"
          end,
        icon: if(assigns[:src], do: assigns.icon, else: "📄")
      )

    ~H"""
    <details class={if @open, do: "mdx inl", else: "mdx"} id={@fid} phx-update="ignore" data-src={@src} data-no-pop open={@open}><summary class="mdx-head"><span class="mdx-row"><span class="mdx-chev" aria-hidden="true"></span><span class="mdx-ico" aria-hidden="true">{@icon}</span><span class="mdx-title">{@title}</span><span :if={@words} class="mdx-meta">{@words} words</span><span :if={!@words && @size} class="mdx-meta">{@size}</span></span><span :if={@preview} class="mdx-preview">{@preview}</span></summary><div class="mdx-panel"><div class="mdx-bar"><a class="mbtn" href={@page} target="_blank" rel="noopener" title="open as a readable page">⤢ Full page</a><a :if={@sha} class="mbtn" href={"/blob/#{@sha}"} download={@name}>↓ Download</a><span class="grow"></span><button type="button" class="mbtn" data-mdclose title="collapse">▴ Collapse</button></div><div class="mdx-body md"><span class="small muted">loading…</span></div></div></details>
    """
  end

  # short enough to read inline: ~40 lines of text
  @inline_bytes 3_000
  defp inline_size?(a) do
    b = a["bytes"] || get_in(a, ["meta", "bytes"])
    w = get_in(a, ["meta", "words"])
    (is_integer(b) and b <= @inline_bytes) or (not is_integer(b) and is_integer(w) and w <= 400)
  end

  defp one_line(s) when is_binary(s),
    do:
      (case String.trim(s) do
         "" -> nil
         t -> t
       end)

  defp one_line(_), do: nil

  @doc "Vega-Lite spec attachments render as charts (the hub's `data-vega` island)."
  def vega?(a), do: String.contains?(String.downcase(to_string(a["mime"])), "vegalite")

  defp doc_link(assigns) do
    ~H"""
    <a :if={@sha && @text} class="f-doc" href={"/blob/#{@sha}/d/text?name=#{URI.encode_www_form(@name)}"} target="_blank" rel="noopener" title={@a["caption"] || @name}>{@icon} {@a["caption"] || @name}<span :if={@size} class="f-dsz"> · {@size}</span></a><a :if={@sha && !@text} class="f-doc" href={"/blob/#{@sha}"} download={@name} title={@a["caption"] || @name}>{@icon} {@a["caption"] || @name}<span :if={@size} class="f-dsz"> · {@size}</span></a><span :if={!@sha} class="f-doc miss" title="not uploaded">{@icon} {@a["caption"] || @name}</span>
    """
  end

  @doc "A card whose only attachment is one text document (no figures, tables or other docs)."
  def solo_doc?(it),
    do:
      length(Map.get(it, :docs) || []) == 1 and (Map.get(it, :figures) || []) == [] and
        (Map.get(it, :tables) || []) == []

  @text_ext ~w(.md .markdown .txt .log .json .jsonl .py .ex .exs .ts .js .rs .sh .toml .yaml .yml .csv .tsv .tex .diff .patch .html .css)
  def text_doc?(a, name) do
    m = to_string(a["mime"])

    a["kind"] in ["markdown", "diff", "html"] or String.starts_with?(m, "text/") or m == "application/json" or
      String.downcase(Path.extname(name)) in @text_ext
  end

  defp doc_name(a),
    do: (get_in(a, ["meta", "name"]) || a["name"] || Path.basename(to_string(a["local_path"] || "file"))) |> to_string()

  defp bare("sha256:" <> s), do: s
  defp bare(s) when is_binary(s) and s != "", do: s
  defp bare(_), do: nil
  defp size(b) when is_integer(b) and b >= 1_048_576, do: "#{Float.round(b / 1_048_576, 1)} MB"
  defp size(b) when is_integer(b) and b >= 1024, do: "#{round(b / 1024)} KB"
  defp size(b) when is_integer(b), do: "#{b} B"
  defp size(_), do: nil

  attr :it, :map, required: true

  def foot(assigns) do
    it = assigns.it

    parts =
      [
        if(it.kind == "result" and it.status != "accepted", do: it.status || ""),
        if(it.files > 0, do: "#{it.files} #{if it.files == 1, do: "file", else: "files"}"),
        if(length(it.figures) > 1, do: "#{length(it.figures)} figures"),
        if(length(it.tables) > 1,
          do: "+#{length(it.tables) - 1} more #{if length(it.tables) == 2, do: "table", else: "tables"}"
        )
      ]
      |> Enum.reject(&(&1 in [nil, ""]))

    assigns = assign(assigns, parts: parts)

    ~H"""
    <div :if={@it[:revision]} class="f-rev small muted">{@it.revision.label} an earlier claim{if(@it.revision.reason, do: " · #{@it.revision.reason}")}</div><div :if={@parts != []} class="f-foot"><span :for={x <- @parts}>{x}</span></div><div :if={@it.docs != []} class="f-docs"><.doc :for={a <- @it.docs} a={a} key={to_string(@it.id)} solo={solo_doc?(@it)} /></div><details :if={@it.older_items != []} class="rp-old" data-no-pop><summary>supersedes {@it.supersedes} earlier</summary><ul><li :for={o <- @it.older_items} data-rp-res={o.id}>{o.claim} <span class="muted">· {o.status}</span></li></ul></details>
    """
  end

  attr :it, :map, required: true
  attr :on, :boolean, default: true
  attr :fday, :boolean, default: false
  attr :exp, :boolean, default: false

  def card(assigns) do
    it = assigns.it
    line = it.kind == "post" and it.figures == [] and it.tables == [] and it.level in ["fyi", "plan", "milestone"]
    hero = it.imgs != [] and it.kind == "result" and it.tables == []
    assigns = assign(assigns, line: line, hero: hero, l: lvl(it))

    ~H"""
    <div class={["f-it", lc(@it), @it.new && "new", @fday && "fday", !@on && "is-off"]} data-id={@it.id} data-kind={@it.kind} data-lv={@it.level} data-day={String.slice(@it.at, 0, 10)}><div class="f-day">{daylabel(@it.at)}</div>
    <%= if @it.kind == "report" do %>
    <.repline it={@it} />
    <% else %><%= if @line do %>
    <div class="f-line" phx-click="pop" phx-value-id={@it.id} tabindex="0" role="button" title="Open the full card">{@it.takeaway}<button :if={@it.text not in [nil, ""]} type="button" class="f-x" phx-click="exp" phx-value-id={@it.id} aria-expanded={to_string(!@exp)} title="Show or hide the text here">›</button><time datetime={@it.at}>{hm(@it.at)}</time></div><div :if={@it.text not in [nil, ""]} class="f-txt open md" hidden={@exp}>{Md.html(@it.text)}</div>
    <% else %>
    <PoliankaWeb.SessionLive.Components.fold id={"rf-#{@it.id}"} k={"card #{lc(@it)}#{if @it.key, do: " key"}"} icon={if @it.key, do: "★", else: "◆"} badge={@l} title={@it.takeaway} open={!@exp}>
    <div class={["f-card", @it.kind == "result" && "res", @it.key && "key"]} phx-click="pop" phx-value-id={@it.id} title="Open the full card">
    <%= cond do %>
    <% @hero -> %>
    <.kline it={@it} l={@l} /><div class="f-take">{@it.takeaway}</div><.carousel it={@it} /><div :if={@it.text not in [nil, ""]} class="f-txt md">{Md.html(@it.text)}</div><.mets it={@it} /><.foot it={@it} />
    <% @it.figures != [] -> %>
    <.kline it={@it} l={@l} /><div class="f-take">{@it.takeaway}</div><div :if={@it.text not in [nil, ""]} class="f-txt md">{Md.html(@it.text)}</div><.carousel it={@it} /><.mets it={@it} /><.foot it={@it} /><.ftab it={@it} />
    <% true -> %>
    <.kline it={@it} l={@l} /><div class="f-take">{@it.takeaway}</div><div :if={@it.text not in [nil, ""]} class="f-txt md">{Md.html(@it.text)}</div><.mets it={@it} /><.ftab it={@it} /><.foot it={@it} />
    <% end %>
    </div>
    </PoliankaWeb.SessionLive.Components.fold>
    <% end %><% end %>
    </div>
    """
  end

  attr :it, :map, required: true
  attr :who, :string, default: nil

  @doc "A turn report as one quiet line (label, title, duration and cost): a click opens the popup."
  def repline(assigns) do
    ~H"""
    <div class="f-xw" id={"xw-#{@it.id}"}>
    <div class={"f-line f-rep rr-#{@it.rep.reason}"} phx-click={Phoenix.LiveView.JS.toggle_class("x-open", to: "#xw-#{@it.id}")} tabindex="0" role="button" title="Show the full report"><span class="lv rep">{@it.rep.label}</span><a :if={@who && @it.node} class="ci-who" href={"/n/#{@it.node}/report"}>{@who}</a><span class="f-rt">{@it.takeaway}</span><span :if={@it.rep.dur} class="f-rc">{@it.rep.dur}</span><span :if={@it.rep.cost} class="f-rc">{@it.rep.cost}</span><time datetime={@it.at}>{hm(@it.at)}</time></div>
    <div class="f-rx"><PoliankaWeb.ReportCard.body v={@it.rep} /><button type="button" class="f-open" phx-click="pop" phx-value-id={@it.id} phx-value-s={@it.node} phx-value-at={@it.at}>Open the full card ›</button><a :if={@it.node} class="f-open" href={"/n/#{@it.node}/report"}>Open full report →</a><button :if={@it.rep.reason == "done" and @it.rep.session != nil and @it.rep[:status] != "complete"} type="button" class="btn sm rx-done" phx-click="complete" phx-value-node={@it.rep.session}>✔ Mark complete…</button></div>
    </div>
    """
  end

  attr :it, :map, required: true
  attr :who, :string, default: nil

  @doc """
  A report that needs the human (blocked / errored: the action-required tier, TS `_report_xcard.html`) as a
  primary card: session chip, ⚠/✖ badge, label, duration, cost, time, the result line, 2 lines of the rest,
  the first figure as a thumbnail; foot: "Open full report →", "✔ Mark complete…" (done, not yet complete)
  and a ⋯ menu. Mark complete sends `phx-click="complete"` with `phx-value-node` to the hosting LiveView.
  """
  def repalert(assigns) do
    v = assigns.it.rep
    thumb = v[:thumb]
    blob = if is_map(thumb), do: get_in(thumb, ["derivs", "thumb480"]) || thumb["blob"]

    assigns =
      assign(assigns,
        v: v,
        blob: blob,
        cap: (is_map(thumb) && thumb["caption"]) || "figure",
        can_done: v.reason == "done" and v.session != nil and v[:status] != "complete"
      )

    ~H"""
    <div class={"xcard rx rr-#{@v.reason} r-alert"} id={"xa-#{@it.id}"}>
    <div class="rx-head"><a :if={@it.node} class="chip rx-sess" href={"/n/#{@it.node}"}>{@who || @v.name || @it.node}</a><span class={"rc-badge rb-#{@v.reason}"} role="img" title={@v.label} aria-label={@v.label}>{badge(@v.reason)}</span><span class="rx-lab">{@v.label}</span><span class="rx-meta"><span :if={@v.dur}>{@v.dur}</span><span :if={@v.cost}>{@v.cost}</span><time datetime={@it.at}>{hm(@it.at)}</time></span>
    <details class="rx-menu"><summary aria-label="More actions" title="More actions">⋯</summary><div class="rx-menu-b"><button type="button" phx-click="pop" phx-value-id={@it.id} phx-value-s={@it.node} phx-value-at={@it.at}>Open the full card</button><a :if={@it.node} href={"/n/#{@it.node}"}>Open the session</a><a :if={@it.node} href={"/n/#{@it.node}/report"}>Open full report</a></div></details></div>
    <div class={["rx-main", @blob && "rx-th"]} phx-click="pop" phx-value-id={@it.id} phx-value-s={@it.node} phx-value-at={@it.at}><div class="rx-text"><div class="rx-result">{@it.takeaway}</div><div :if={@v.rest != ""} class="rx-take">{@v.rest}</div></div><span :if={@blob} class="rx-img"><img loading="lazy" decoding="async" src={"/blob/#{@blob}/d/thumb480"} alt={@cap} /></span></div>
    <div class="rx-foot"><a :if={@it.node} class="rx-open" href={"/n/#{@it.node}/report"}>Open full report →</a><button :if={@can_done} type="button" class="btn sm rx-done" phx-click="complete" phx-value-node={@v.session}>✔ Mark complete…</button></div>
    </div>
    """
  end

  defp badge(r), do: %{"done" => "✔", "blocked" => "⚠", "errored" => "✖", "killed" => "■", "aborted" => "■"}[r] || "•"

  attr :it, :map, required: true
  attr :from, :string, default: nil

  @doc """
  A session's milestone, result or turn report inside a chat (manager chat, session transcript), as the
  report page's card: key results and milestones as the full accented card, other results as one line,
  reports as the quiet report line. A click anywhere opens the popup viewer (`PoliankaWeb.CardPop`).
  """
  def chat_item(assigns) do
    it = assigns.it
    full = it[:full] == true or it.key or it.kind == "result"
    assigns = assign(assigns, full: full, l: lvl(it), node: it[:node], pop: it.kind != "report")

    ~H"""
    <article class={["citem", lc(@it), @full && "full", @it.key && "key"]} data-id={@it.id} phx-click={@pop && "pop"} phx-value-id={@pop && @it.id} tabindex={@pop && "0"} role={@pop && "button"} title={@pop && "Open the full card"}>
    <%= cond do %>
    <% @it.kind == "report" and @it.rep.reason in ["blocked", "errored"] -> %><.repalert it={@it} who={@from} />
    <% @it.kind == "report" -> %><.repline it={@it} who={@from} />
    <% @full -> %>
    <div class={["f-card", @it.kind == "result" && "res", @it.key && "key", "rm"]}>
    <div class="ci-tm"><time datetime={@it.at}>{daylabel(@it.at) <> " "}<br />{hm(@it.at)}</time></div><div class="ci-bd"><div class="f-take">{@it.takeaway}</div><.ci_head it={@it} l={@l} node={@node} from={@from} /><.ci_body it={@it} /></div>
    </div>
    <% true -> %>
    <div class="f-xw" id={"xw-#{@it.id}"}>
    <div class="f-line f-res"><span class="lv res">{@l}</span><a :if={@node} class="ci-who" href={"/n/#{@node}/report"}>{@from || @node}</a><span class="f-rt">{@it.takeaway}</span><span :if={@it[:confidence]} class="f-conf">{@it.confidence}</span><time datetime={@it.at}>{hm(@it.at)}</time></div>
    </div>
    <% end %>
    </article>
    """
  end

  attr :it, :map, required: true
  attr :l, :string, required: true
  attr :node, :string, default: nil
  attr :from, :string, default: nil

  defp ci_head(assigns) do
    ~H"""
    <div class="ci-h f-k"><span :if={newer(@it)} class="cl-v" title="Open to browse its versions">{newer(@it)}</span><span :if={@l != ""} class={"lv #{lc(@it)}"}>{@l}</span><a :if={@node} class="ci-who" href={"/n/#{@node}/report"}>{@from || @node}</a><span :if={@it[:confidence]} class="f-conf">confidence {@it.confidence}</span><time datetime={@it.at}>{hm(@it.at)}</time></div>
    """
  end

  attr :it, :map, required: true

  defp ci_body(assigns) do
    ~H"""
    <.carousel it={@it} /><div :if={@it.text not in [nil, ""]} class="f-txt md">{Md.html(@it.text)}</div><.mets it={@it} /><.ftab it={@it} /><.foot it={@it} />
    """
  end

  attr :it, :map, required: true
  attr :l, :string, required: true

  def kline(assigns) do
    ~H"""
    <div class="f-k"><span :if={@l != ""} class={"lv #{lc(@it)}"}>{@l}</span><span :if={@it[:confidence]} class="f-conf">confidence {@it.confidence}</span><time datetime={@it.at}>{hm(@it.at)}</time></div>
    """
  end

  attr :it, :map, required: true
  attr :on, :boolean, default: false

  def tile(assigns) do
    ~H"""
    <div class={["f-tile", @it.figures == [] && "txt", @it.new && "new", @on && "on"]} data-id={@it.id} phx-click="pop" phx-value-id={@it.id} tabindex="0" role="button" title="Open the full card">
    <%= cond do %>
    <% @it.thumb && @it.thumb.video -> %><div class="f-tvid"><img onerror={miss_js()} loading="lazy" decoding="async" src={@it.thumb.src} alt="" /><span>▶</span></div>
    <% @it.thumb -> %><img onerror={miss_js()} loading="lazy" decoding="async" src={@it.thumb.src} alt="" />
    <% @it.figures != [] -> %><div class="f-tvid">▶ video</div>
    <% true -> %>
    <% end %>
    <div class="cap">{@it.takeaway}</div><div class="tm"><time datetime={@it.at}>{hm(@it.at)}</time>{if length(@it.figures) > 1, do: " · #{length(@it.figures)} fig"}{if @it.tables != [], do: " · table"}</div></div>
    """
  end

  attr :it, :map, required: true

  def pinrow(assigns) do
    ~H"""
    <div class={["f-it res", @it.new && "new"]} data-id={@it.id}><div class="f-card res f-pin" phx-click="pop" phx-value-id={@it.id} title="Open the full card"><div class="f-mo pin"><div><div class="f-k"><span class="lv res">{if @it.kind == "result", do: "Key result", else: (lvl(@it) != "" && lvl(@it)) || "Pinned"}</span><time datetime={@it.at}>{hm(@it.at)}</time></div><div class="f-take">{@it.takeaway}</div><div :if={@it[:revision]} class="f-rev small muted">{@it.revision.label} an earlier claim{if(@it.revision.reason, do: " · #{@it.revision.reason}")}</div><div class="f-foot"><span>{@it.status || ""}</span><span :if={length(@it.figures) > 1}>{length(@it.figures)} figures</span><span :if={@it.tables != []}>{plural(length(@it.tables), "table")}</span><span :if={@it.docs != []}>{plural(length(@it.docs), "document")}</span></div><details :if={@it.older_items != []} class="rp-old" data-no-pop><summary>supersedes {@it.supersedes} earlier</summary><ul><li :for={o <- @it.older_items}>{o.claim} <span class="muted">· {o.status}</span></li></ul></details></div><a :if={@it.thumb} class={["lb pinimg", @it.thumb.video && "vid"]} data-lightbox href={@it.thumb.view || @it.thumb.full} data-full={@it.thumb.full} data-caption={@it.thumb.caption || @it.takeaway} target="_blank"><img onerror={miss_js()} loading="eager" decoding="async" src={@it.thumb.src} alt="" /><span :if={@it.thumb.video} class="pv">▶</span></a></div></div></div>
    """
  end

  attr :it, :map, required: true
  attr :rows, :boolean, default: false
  attr :here, :string, default: nil, doc: "id of the chat card the popup opened from"

  @doc "The full card shown in the popup viewer (port of reports.py popup_card)."
  def popcard(assigns) do
    ~H"""
    <div class="p-card" data-pop-card data-title={@it.takeaway} data-id={@it.id}>
    <div class="p-k"><span :if={lvl(@it) != "" and !@it[:cl]} class={"lv #{lc(@it)}"}>{lvl(@it)}</span><span :if={@it.status && @it.status != "accepted"} class="chip">{@it.status}</span><span :if={@it[:confidence]} class="chip">confidence {@it.confidence}</span><span :if={@it[:rep] && @it.rep.dur} class="chip">⏱ {@it.rep.dur}</span><span :if={@it[:rep] && @it.rep.cost} class="chip">{@it.rep.cost}</span><a :if={@it[:node] && @it.kind != "result"} class="chip" href={"/n/#{@it.node}/report"}>{(@it[:rep] && @it.rep.name) || "report"} ›</a><time datetime={@it.at}>{md_hm(@it.at)}</time></div>
    <div class={["p-take", @it[:cl] && "p-cltitle"]}>{if @it[:cl], do: @it.cl.title, else: @it.takeaway}</div>
    <p :if={@it[:revision]} class="small muted">{@it.revision.label} an earlier claim: {@it.revision.claim || "(no text)"}</p>
    <.claim_pop :if={@it[:cl]} c={@it.cl} part="top" rid={@it.id} here={@here} />
    <.carousel :if={@it.imgs != [] or @it.vids != []} it={@it} />
    <.claim_pop :if={@it[:cl]} c={@it.cl} part="mid" />
    <div :if={@it.kind == "report"} class="p-txt p-rep"><PoliankaWeb.ReportCard.body v={@it.rep} /></div>
    <div :if={@it.kind != "report" and @it.text not in [nil, ""]} class="p-txt md">{Md.html(@it.text)}</div>
    <div :for={{tb, i} <- Enum.with_index(@it.tables)} class="p-tabw"><PoliankaWeb.Ptable.ptable t={tb} id={"pt-#{@it.id}-#{i}"} limit={if @rows, do: 0, else: 12} /></div>
    <.mets it={@it} /><div :if={@it.docs != []} class="f-docs"><.doc :for={a <- @it.docs} a={a} key={"pop-#{@it.id}"} solo={solo_doc?(@it)} /></div>
    <.claim_pop :if={@it[:cl]} c={@it.cl} part="end" />
    <details :if={@it.older_items != [] and !@it[:cl]} class="rp-old" open><summary>supersedes {@it.supersedes} earlier</summary><ul><li :for={o <- @it.older_items}>{o.claim} <span class="muted">· {o.status}</span></li></ul></details>
    <p :if={@it.kind == "result"} class="small"><a href={"/r/#{@it.id}"}>result page →</a></p>
    </div>
    """
  end

  attr :commits, :list, required: true
  attr :checks, :list, default: []
  attr :done_when, :list, default: []
  attr :access_now, :string, default: nil
  attr :change, :string, default: nil
  attr :why, :string, default: nil
  attr :risks, :list, default: []
  attr :follow, :list, default: []

  @doc """
  Development section (spec 2.1, R11): the session's commits newest first, folded by default.
  Each row: message left; sha · time, +/− · files, and the claims it led to right, dim. A row opens the diff popup.
  """
  def dev(assigns) do
    cs = Enum.filter(assigns.commits, &is_map/1)
    ck = Enum.filter(assigns.checks, &is_map/1)

    assigns =
      assign(assigns,
        cs: cs,
        ck: ck,
        last: cs |> Enum.map(& &1["at"]) |> Enum.reject(&(&1 in [nil, ""])) |> Enum.max(fn -> nil end),
        n_checked: Enum.count(cs, &((&1["checks"] || []) != [])),
        n_failed: Enum.count(ck, & &1["failed"]),
        ft: PoliankaWeb.ReportLive.Git.files_touched(cs),
        dw_done: Enum.count(assigns.done_when, &(&1["state"] == "done")),
        dw_n: Enum.count(assigns.done_when, &(&1["state"] != "dropped"))
      )

    ~H"""
    <section class="rp-b rp-dev" id="rp-s-dev" aria-label="Development">
    <div :if={@change} class="rp-change" id="rp-change"><div class="rp-k">Change</div><div class="rp-lead">{@change}<div :if={@why} class="rp-why">Why: {@why}</div></div></div>
    <p :if={@cs != []} class="cm-l rp-headc">Last commit <code>{String.slice(to_string(hd(@cs)["sha"]), 0, 7)}</code>{if Model.et(hd(@cs)["at"]), do: " · #{Model.et(hd(@cs)["at"])} ET"} · {length(@cs)} {if length(@cs) == 1, do: "commit", else: "commits"}</p>
    <.commits_fold :if={@cs != []} cs={@cs} last={@last} />
    <.done_when_sec :if={@done_when != []} done_when={@done_when} dw_done={@dw_done} dw_n={@dw_n} access_now={@access_now} />
    <details :if={@ck != []} class={["rp-devf", @n_failed > 0 && "rp-amber"]} id="rp-checks"><summary class="rp-k">Checks · <span :if={@cs != []}>{@n_checked}/{length(@cs)} commits checked</span><span :if={@cs == []}>{length(@ck)} runs</span><span :if={@n_failed > 0}> · {@n_failed} failed</span> <span class="rp-chev" aria-hidden="true">›</span></summary>
    <div class="cks">
    <div :for={k <- @ck} class={["ck", k["failed"] && "ck-fail"]}>
    <span class="ck-cmd" title={k["cmd"]}>{k["cmd"]}</span>
    <span class="ck-r"><span class="cm-l">{k["outcome"]}</span><span :if={Model.et(k["at"])} class="cm-l">{Model.et(k["at"])}</span></span>
    </div>
    </div>
    </details>
    <div :if={@risks != []} class="rp-dl" id="rp-risks"><div class="rp-k">Risks</div><div :for={x <- @risks} class="dl-row"><span class="dl-g rp-amber" aria-hidden="true">!</span>{x}</div></div>
    <details :if={@ft != []} class="rp-devf" id="rp-files"><summary class="rp-k">Files touched · {length(@ft)} <span class="rp-chev" aria-hidden="true">›</span></summary>
    <div class="fts">
    <div :for={f <- @ft} class="ft"><span class="ft-p" title={f["path"]}>{f["path"]}</span><span class="cm-l">+{f["ins"]} −{f["del"]}{if f["n"] > 1, do: " · #{f["n"]} commits"}</span></div>
    </div>
    </details>
    <div :if={@follow != []} class="rp-dl" id="rp-follow"><div class="rp-k">Follow-ups</div><div :for={x <- @follow} class="dl-row"><span class="dl-g" aria-hidden="true">→</span>{x}</div></div>
    </section>
    """
  end

  attr :cs, :any, default: nil
  attr :last, :any, default: nil

  defp commits_fold(assigns) do
    ~H"""
    <details class="rp-devf" id="rp-commits"><summary class="rp-k">Commits · {length(@cs)}<span :if={@last && Model.et(@last)}> · last {Model.et(@last)}</span><span class="rp-kn"> · newest first · click for diff</span> <span class="rp-chev" aria-hidden="true">›</span></summary>
    <div class="cmts">
    <button :for={c <- @cs} type="button" class="cmt" phx-click="diff" phx-value-sha={c["sha"]} title={c["msg"]}>
    <span class="cm-msg">{c["msg"] || "(no message)"}</span>
    <span class="cm-r">
    <span class="cm-l"><code class="cm-sha">{String.slice(to_string(c["sha"]), 0, 7)}</code>{if Model.et(c["at"]), do: " · #{Model.et(c["at"])}"}</span>
    <span :if={c["files"] || (c["checks"] || []) != []} class={["cm-l", Enum.any?(c["checks"] || [], & &1["failed"]) && "cm-fail"]} title={Enum.join(Enum.map(c["checks"] || [], &"#{&1["cmd"]}: #{&1["outcome"]}") ++ (c["paths"] || []), "\n")}>{Enum.join(Enum.reject([c["files"] && "+#{c["ins"]} −#{c["del"]}", c["files"] && plural_files(c["files"]), (c["checks"] || []) != [] && "checks #{check_sum(c["checks"])}"], &(&1 in [nil, false])), " · ")}</span>
    <span :if={(c["led"] || []) != []} class="cm-l cm-led" title={Enum.join(c["led"], "\n")}>led to {Enum.join(c["led"], " · ")}</span>
    </span>
    </button>
    </div>
    </details>
    """
  end

  attr :done_when, :any, default: nil
  attr :dw_done, :any, default: nil
  attr :dw_n, :any, default: nil
  attr :access_now, :any, default: nil

  defp done_when_sec(assigns) do
    ~H"""
    <div class="rp-dw" id="rp-donewhen">
    <div class="rp-k">Done when · {@dw_done} of {@dw_n}</div>
    <div :for={i <- @done_when} class={["dw", "dw-" <> i["state"]]}>
    <span class="dw-m" aria-hidden="true">{case i["state"] do "done" -> "✓"; "dropped" -> "×"; _ -> "○" end}</span>
    <span class="dw-t">{i["text"]}<span :if={i["need"]} class="dw-need">{i["need"]}</span></span>
    <span :if={i["note"] || i["evidence"]} class="cm-l dw-n" title={Enum.join(Enum.reject([i["note"], i["evidence"]], &is_nil/1), " · ")}>{i["note"] || i["evidence"]}</span>
    </div>
    <p :if={@access_now} class="cm-l rp-access">Access now: {@access_now}</p>
    </div>
    """
  end

  defp plural_files(1), do: "1 file"
  defp plural_files(n), do: "#{n} files"

  defp check_sum(cks) do
    f = Enum.count(cks, & &1["failed"])
    if f > 0, do: "#{f}/#{length(cks)} failed", else: "#{length(cks)} passed"
  end

  attr :diff, :map, default: nil

  @doc "The diff popup of one commit (`git show --stat --patch`), lines coloured by their first character."
  def diff_dlg(%{diff: nil} = assigns), do: ~H""

  def diff_dlg(assigns) do
    ~H"""
    <dialog class="cdlg rp-diffdlg" id="rp-diff" open data-autoshow phx-hook="AutoModal" phx-window-keydown="undiff" phx-key="Escape" aria-label={"Commit #{String.slice(@diff.sha, 0, 7)}"}>
    <div class="cdlg-body">
    <div class="rp-diffbar"><code>{String.slice(@diff.sha, 0, 12)}</code><span :if={@diff[:msg]}> · {@diff.msg}</span><button type="button" class="p-x" phx-click="undiff" data-dlg-close aria-label="Close" title="Close (Esc)">✕</button></div>
    <p :if={@diff[:error]} class="small muted">{@diff.error}</p>
    <pre :if={@diff[:text]} class="rp-diffpre"><span :for={l <- String.split(@diff.text, "\n")} class={dl_class(l)}>{l}{"\n"}</span></pre>
    <p :if={(@diff[:cut] || 0) > 0} class="small muted">… {@diff.cut} more lines not shown</p>
    </div>
    </dialog>
    """
  end

  defp dl_class("+++" <> _), do: "dh"
  defp dl_class("---" <> _), do: "dh"
  defp dl_class("+" <> _), do: "da"
  defp dl_class("-" <> _), do: "dd"
  defp dl_class("@@" <> _), do: "dn"
  defp dl_class("diff --git" <> _), do: "dh"
  defp dl_class(_), do: nil

  attr :notes, :list, required: true

  @doc "Notes and update rows (claims-only): muted one-liners under the claims, folded."
  def notes_fold(assigns) do
    ~H"""
    <details class="rp-notes" id="rp-notes">
      <summary class="rp-k">Notes · {length(@notes)} <span class="rp-chev">›</span></summary>
      <div :for={n <- @notes} class={"nt-row nt-#{n.kind}"} id={"nt-#{n.id}"}>
        <span class="nt-t">{PoliankaWeb.ReportLive.Model.et(n.at)}</span>
        <span class="nt-x">{n.text}</span>
      </div>
    </details>
    """
  end

  attr :cl, :list, required: true
  attr :small, :boolean, default: false

  @doc "Claims list (spec 2.1): figure left, time and title right; a key claim with a figure goes full width; ruled out struck through."
  def claims(assigns) do
    n_out = Enum.count(assigns.cl, &(&1.cl.state == "ruled_out"))
    assigns = assign(assigns, n_out: n_out, n_cur: length(assigns.cl) - n_out)

    ~H"""
    <section class={["rp-b rp-cls", @small && "sm"]} id="rp-s-claims" aria-label="Claims">
    <div class="rp-k">Claims <span class="muted">· {@n_cur} current{if @n_out > 0, do: " · #{@n_out} ruled out"} · newest first</span></div>
    <div class="cls"><.crow :for={it <- @cl} it={it} small={@small} /></div>
    </section>
    """
  end

  attr :it, :map, required: true
  attr :small, :boolean, default: false

  def crow(assigns) do
    c = assigns.it.cl
    out = c.state == "ruled_out"
    # Carousels everywhere (Lili 01:33): a full-size claim row shows its figures as the same thumbnail row as the
    # popup, never a larger first image; the compact overview rows keep one small thumb.
    car = !out && !assigns.small && (assigns.it.imgs != [] or assigns.it.vids != [])
    vid = !car && !out && assigns.it.imgs == [] && List.first(assigns.it.vids)
    media = !car && !out && (vid || assigns.it.thumb)
    narrow = match?(%{kind: "narrowed"}, List.last(c.versions))
    assigns = assign(assigns, c: c, out: out, vid: vid, media: media, narrow: narrow, car: car)

    ~H"""
    <div class={["cl", @it.key && !@out && "key", @car && "car", @out && "out", @narrow && "narrow", !@media && "nomedia", @it.new && "new", @it[:ans] && "ans"]} data-id={@it.id} phx-click="pop" phx-value-id={@it.id} title="Open the claim">
    <div class="ctm"><time datetime={@it.at}>{daylabel(@it.at) <> " "}<br />{hm(@it.at)}</time></div>
    <div class="cb"><div class="tt"><%= if @out do %><s>{@c.title}</s><% else %>{@c.title}<% end %></div>
    <div :if={@media} class="cf"><%= if @vid do %><div class="vw" data-no-pop><video preload="none" playsinline poster={(@it.thumb && @it.thumb.video && @it.thumb.src) || "/blob/#{@vid["blob"]}/d/poster"} src={"/blob/#{@vid["blob"]}/d/stream"}></video><span class="play" aria-hidden="true">▶</span></div><div :if={@vid["caption"]} class="vcap">{@vid["caption"]}</div><% else %><a class="lb" data-lightbox href={@it.thumb.view || @it.thumb.full} data-full={@it.thumb.full} data-caption={@it.thumb.caption || @c.title} target="_blank" data-no-pop><img onerror={miss_js()} loading="lazy" decoding="async" src={@it.thumb.src} alt={@it.thumb.caption || ""} /><span :if={@it.thumb.video} class="pv">▶</span></a><% end %></div>
    <div class="ct"><span :if={@c.v > 1}>v{@c.v}</span><span :if={@it[:node_name]} class="cl-who">{@it[:node_name]}</span><span :if={@it[:ans]} class="cl-ans">answer</span><span :if={@it.status == "rejected"}>rejected</span></div>
    <div :if={@out && @c.reason} class="rw">{@c.reason}</div><div :if={!@small && !@out && @c[:summary] not in [nil, ""]} class="f-txt md cl-sum">{Md.html(@c[:summary])}</div><.carousel :if={@car} it={@it} /><.mets :if={!@small && !@out} it={@it} /><.ftab :if={!@small && !@out && (@it[:tables] || []) != []} it={@it} /></div>
    </div>
    """
  end

  attr :c, :map, required: true
  attr :part, :string, default: "all"
  attr :rid, :string, default: nil, doc: "the shown version's result id: the version line gets Pick"
  attr :here, :string, default: nil, doc: "id of the chat card the popup opened from: its version pill reads \"here\""

  @doc """
  The claim part of the popup, in spec order around the media: `top` (meta, ruled-out
  line, summary) before the figures, `mid` (limitations) before the free text, `end`
  (method, ruled out, revisions, used by) last. `all` renders every part.
  A claim with versions shows one pill per version ("latest", and "here" for the chat card's version) and a line for the
  shown version: `vN · time · changed: why`, Pick (`pick_version`, with `rid`) or "you picked this", and Latest ›.
  """
  def claim_pop(assigns) do
    assigns = assign(assigns, p: fn x -> assigns.part in ["all", x] end)

    ~H"""
    <div class={"p-cl p-cl-#{@part}"}>
    <%= if @p.("top") do %>
    <.versions :if={@c.v > 1} c={@c} rid={@rid} here={@here} />
    <p :if={meta_line(@c) != ""} class="p-clmeta small muted">{meta_line(@c)}</p>
    <p :if={@c.state == "ruled_out" && @c.reason} class="p-clout">Ruled out: {@c.reason}</p>
    <div :if={@c.summary not in [nil, ""]} class="p-cls"><div class="rp-k">Summary</div><div class="md">{Md.html(@c.summary)}</div></div>
    <% end %>
    <div :if={@p.("mid") && @c.limitations != []} class="p-cls"><div class="rp-k">Limitations</div><ul class="rp-list"><li :for={x <- @c.limitations}>{x}</li></ul></div>
    <%= if @p.("end") do %>
    <div :if={@c.method not in [nil, ""]} class="p-cls"><div class="rp-k">Method</div><div class="md">{Md.html(@c.method)}</div></div>
    <div :if={@c.ruled_out != []} class="p-cls"><div class="rp-k">Ruled out</div><ul class="rp-list"><li :for={x <- @c.ruled_out}>{x}</li></ul></div>
    <div :if={(@c[:used_by] || []) != []} class="p-cls p-used muted small" id="p-used">Used by: {Enum.join(@c[:used_by], " · ")}</div>
    <% end %>
    </div>
    """
  end

  attr :c, :map, required: true
  attr :rid, :string, default: nil
  attr :here, :string, default: nil

  defp versions(assigns) do
    c = assigns.c
    at = c[:posted] || c.v
    assigns = assign(assigns, at: at, x: Enum.find(c.versions, &(&1.v == at)), last: List.last(c.versions))

    ~H"""
    <div class="p-vs" role="group" aria-label="Versions"><span class="p-vk">Versions</span><button :for={y <- @c.versions} type="button" class={["p-v", y.v == @at && "on", @c[:picked] == y.v && "pk"]} phx-click="pop" phx-value-id={y.id} phx-value-vp="1" aria-pressed={to_string(y.v == @at)} title={hm(y.at)}>v{y.v}<small :if={y.v == @c.v}> latest</small><small :if={@here && y.id == @here && y.v != @c.v}> here</small></button></div>
    <div :if={@x} class={["p-vnote", @at < @c.v && "old"]}><span><b>v{@x.v}</b> · <time datetime={@x.at}>{md_hm(@x.at)}</time> · {if @x.v > 1, do: "changed: #{(shown_reason(@x.reason) && @x.reason) || @x.kind}", else: "first version"}</span><b :if={@c[:picked] == @at} class="p-picked">you picked this</b><button :if={@rid && @c[:picked] != @at} type="button" class="btn small p-pick" phx-click="pick_version" phx-value-id={@rid} phx-value-v={@at} id={"pick-#{@rid}-#{@at}"}>Pick</button><button :if={@at < @c.v} type="button" class="btn small ghost p-back" phx-click="pop" phx-value-id={@last.id} phx-value-vp="1">Latest ›</button></div>
    """
  end

  @doc "The tag of a chat claim posted at an earlier version than its newest: `v1 · newer v5` (nil otherwise)."
  def newer(%{cl: %{posted: p, v: v}}) when is_integer(p) and p < v, do: "v#{p} · newer v#{v}"
  def newer(_), do: nil

  defp meta_line(c),
    do:
      Enum.join(
        Enum.reject(
          [c.label, c.state == "ruled_out" && "ruled out"],
          &(&1 in [nil, false, ""])
        ),
        " · "
      )

  # read-time migration reasons ("migrated", "migrated (v3 in text)") are bookkeeping, not news
  defp shown_reason(r) when is_binary(r), do: not String.starts_with?(r, "migrated")
  defp shown_reason(_), do: false

  attr :c, :map, required: true
  attr :open, :boolean, default: false

  def claim(assigns) do
    ~H"""
    <div class={["rp-claim", @c[:chg] && "rp-chg", @open && "ev-open"]} data-rp-claim={@c.id}>
    <p class="rp-ctext" phx-click={if(@c.result, do: "pop", else: "ev")} phx-value-id={if(@c.result, do: @c.result.id, else: @c.id)} role="button" tabindex="0">{@c.text}<span :if={@c.result} class={"rp-rstate rs-#{@c.result.status}"}> · {@c.result.word}</span> <em :if={@c.mark} class={"rp-lab lab-#{@c.mark}"}>{@c.mark}</em>
    <button :if={@c.evidence != [] || @c.confidence || @c.result} type="button" class="rp-ev" phx-click="ev" phx-value-id={@c.id} aria-expanded={to_string(@open)}>evidence ▸</button></p>
    <div :if={@c.evidence != [] || @c.confidence || @c.result} class="rp-evc small"><span :if={!@c.mark} class="chip">{@c.label}</span><span :if={@c.confidence} class={"chip rp-conf conf-#{@c.confidence}"}>confidence {@c.confidence}</span><%= for e <- @c.evidence do %><%= cond do %><% e["type"] == "result" -> %><a class="chip" href={"/r/#{e["ref"]}"}>result {e["ref"]}</a><% e["type"] == "commit" -> %><span class="chip mono">commit {String.slice(to_string(e["ref"]), 0, 9)}</span><% e["type"] == "paper" and String.starts_with?(to_string(e["ref"]), "http") -> %><a class="chip" href={e["ref"]} target="_blank" rel="noopener noreferrer nofollow">paper</a><% true -> %><span class="chip" title={e["ref"]}>{e["type"]} · {trunc(to_string(e["ref"]), 48)}</span><% end %><% end %><span :if={@c.result && @c.result.status != "unknown"} class="rp-racts"><a class="small" href={"/r/#{@c.result.id}"}>card</a></span></div>
    </div>
    """
  end

  def trunc(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n - 3) <> "...", else: s)

  attr :chat, :list, required: true
  attr :name, :string, required: true
  attr :rev, :integer, default: 1

  def chatbox(assigns) do
    ~H"""
    <div id="rp-chatbox">
    <div class="rp-chat-h small"><b>chat with {@name}</b></div>
    <div class="rp-msgs"><div :for={x <- @chat} class={["rp-msg", x.you && "you", x[:note] && "note"]}><div :if={x[:note]} class="rp-note tiny muted">◈ {trunc(x.text, 160)}</div><div :if={!x[:note]} class="rp-who tiny">{if x.you, do: "you", else: "session"}{if x.ts, do: " · #{hm(x.ts)}"}</div><div :if={!x[:note]} class="rp-mt">{trunc(x.text, 600)}</div></div><p :if={@chat == []} class="muted small">No messages yet.</p></div>
    <form class="rp-chatf" phx-submit="send"><label class="sr-only" for="rp-msg">Reply about report v{@rev}</label><textarea id="rp-msg" name="text" rows="1" placeholder={"Reply about v#{@rev}…"}></textarea><button class="btn sm primary">Send</button></form>
    </div>
    """
  end

  attr :f, :map, required: true
  attr :part, :string, default: "all"

  @doc "Footer blocks (spec 1.5): Choices made, Connected, Problems, Compute. Each shows only when it has rows."
  def footblocks(assigns) do
    f = assigns.f
    part = assigns[:part] || "all"
    ch = if part in ["all", "choices"], do: f.choices, else: []

    {co, pr, cp} =
      if part in ["all", "rest"],
        do: {f.connected, f.problems, f.compute},
        else: {[], [], %{watches: 0, jobs: 0, running: 0}}

    assigns =
      assign(assigns,
        ch: ch,
        co: co,
        pr: pr,
        cp: cp,
        any: ch != [] or co != [] or pr != [] or cp.watches > 0 or cp.jobs > 0
      )

    foot_section(assigns)
  end

  defp foot_section(assigns) do
    ~H"""
    <section :if={@any} class="rp-foot" id={"rp-s-foot" <> if(@part == "all", do: "", else: "-" <> @part)} aria-label="Choices, connections, problems, compute">
      <div :if={@ch != []} class="rp-fb" id="rp-choices">
        <div class="rp-k">Choices made · {length(@ch)}</div>
        <div :for={c <- @ch} class="fb-row">
          <span class="fb-t">{if c.at, do: PoliankaWeb.ReportLive.Model.et(c.at)}</span>
          <span class="fb-x">{c.text}<a :if={c.who == "assumed"} class="fb-ov" href="/inbox">Override</a><span :if={c.why} class="fb-why"> · {c.why}</span></span>
          <span class={["fb-who", c.who == "assumed" && "fb-as"]}>{c.who}</span>
        </div>
      </div>
      <div :if={@co != []} class="rp-fb" id="rp-connected">
        <div class="rp-k">Connected</div>
        <div :for={c <- @co} class="fb-row"><span class="fb-t">{c.rel}</span><a class="fb-x" href={"/n/#{c.id}/report"}>{c.name}</a></div>
      </div>
      <div :if={@pr != []} class="rp-fb" id="rp-problems">
        <div class="rp-k">Problems · {length(@pr)}</div>
        <div :for={p <- @pr} class="fb-row">
          <span class="fb-t">{if p.at, do: PoliankaWeb.ReportLive.Model.et(p.at)}</span>
          <span class="fb-x">{p.text}<span class="fb-why"> → {p.res || "unresolved"}</span></span>
        </div>
      </div>
      <div :if={@cp.watches > 0 or @cp.jobs > 0} class="rp-fb" id="rp-compute">
        <div class="rp-k">Compute</div>
        <div class="fb-row"><span class="fb-x">{@cp.jobs} jobs · {@cp.watches} watches{if @cp.running > 0, do: " · #{@cp.running} running"}</span></div>
      </div>
    </section>
    """
  end
end
