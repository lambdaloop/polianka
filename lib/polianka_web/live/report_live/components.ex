defmodule PoliankaWeb.ReportLive.Components do
  @moduledoc "Report page pieces (port of _report_body.html, _feed_card.html, _report_claim.html, _report_chat.html)."
  use Phoenix.Component
  alias PoliankaWeb.SessionLive.Md
  alias PoliankaWeb.ReportLive.Model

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

  def miss_js, do: "var h=this.closest('a.lb')||this,s=document.createElement('span');s.className='f-miss'+(h.classList.contains('pinimg')?' pinimg':'');s.setAttribute('role','img');s.textContent='figure unavailable';h.replaceWith(s)"

  def plural(n, w), do: "#{n} #{w}#{if n != 1, do: "s"}"

  def lvl(%{kind: "result", key: k}), do: if(k, do: "Key result", else: "Result")
  def lvl(it), do: %{"milestone" => "Milestone", "plan" => "Plan", "scope_change" => "Scope change"}[it.level] || ""
  def lc(%{kind: "result"}), do: "res"
  def lc(it), do: %{"milestone" => "ms", "plan" => "plan", "scope_change" => "plan"}[it.level] || ""

  def pass(_it, "all"), do: true
  def pass(it, "new"), do: it.new
  def pass(it, "ms"), do: it.level == "milestone"
  def pass(it, "res"), do: it.kind == "result"
  def pass(it, "fig"), do: it.figures != []
  def pass(_, _), do: true

  @doc "Feed layout (feed.js apply): [{item, card_on, tile_on, fday}] plus tail count."
  def layout(feed, view, filter, cap) do
    capn = if cap == "all", do: :infinity, else: String.to_integer(cap)

    {rows, {_, _, tail, any}} =
      Enum.map_reduce(feed, {0, nil, 0, 0}, fn it, {rank, prev, tail, any} ->
        ok = pass(it, filter)
        as_card = ok and view != "sheet" and (capn == :infinity or rank < capn)
        as_tile = ok and not as_card
        day = sl(it.at, 0, 10)
        fday = as_card and day != prev
        {{it, as_card, as_tile, fday}, {rank + if(ok, do: 1, else: 0), if(as_card, do: day, else: prev), tail + if(as_tile, do: 1, else: 0), any + if(ok, do: 1, else: 0)}}
      end)

    {rows, tail, any}
  end

  # ---- image link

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

  attr :it, :map, required: true

  def foot(assigns) do
    it = assigns.it

    parts =
      [
        if(it.kind == "result", do: it.status || ""),
        if(it.files > 0, do: "#{it.files} #{if it.files == 1, do: "file", else: "files"}"),
        if(length(it.figures) > 1, do: "#{length(it.figures)} figures"),
        if(it.tables != [], do: "#{length(it.tables)} #{if length(it.tables) == 1, do: "table", else: "tables"}")
      ]
      |> Enum.reject(&(&1 in [nil, ""]))

    assigns = assign(assigns, parts: parts)

    ~H"""
    <div :if={@parts != []} class="f-foot"><span :for={x <- @parts}>{x}</span></div><div :if={@it.docs != []} class="f-docs"><span :for={a <- @it.docs} class="f-doc">{if a["kind"] == "markdown", do: "📄", else: if(a["mime"] == "image/svg+xml", do: "🖼", else: "📎")} {a["caption"] || get_in(a, ["meta", "name"]) || a["name"] || "file"}</span></div><details :if={@it.older_items != []} class="rp-old" data-no-pop><summary>supersedes {@it.supersedes} earlier</summary><ul><li :for={o <- @it.older_items} data-rp-res={o.id}>{o.claim} <span class="muted">· {o.status}</span></li></ul></details>
    """
  end

  attr :it, :map, required: true
  attr :on, :boolean, default: true
  attr :fday, :boolean, default: false
  attr :exp, :boolean, default: false

  def card(assigns) do
    it = assigns.it
    line = it.kind == "post" and it.figures == [] and it.tables == [] and it.level in ["fyi", "plan"]
    hero = it.imgs != [] and (it.level == "milestone" or it.kind == "result") and it.tables == []
    assigns = assign(assigns, line: line, hero: hero, l: lvl(it))

    ~H"""
    <div class={["f-it", lc(@it), @it.new && "new", @fday && "fday", !@on && "is-off"]} data-id={@it.id} data-kind={@it.kind} data-lv={@it.level} data-day={String.slice(@it.at, 0, 10)}><div class="f-day">{daylabel(@it.at)}</div>
    <%= if @line do %>
    <div class="f-line" phx-click="pop" phx-value-id={@it.id} tabindex="0" role="button" title="Open the full card">{@it.takeaway}<button :if={@it.text not in [nil, ""]} type="button" class="f-x" phx-click="exp" phx-value-id={@it.id} aria-expanded={to_string(@exp)} title="Show the text here">›</button><time datetime={@it.at}>{hm(@it.at)}</time></div><div :if={@it.text not in [nil, ""]} class="f-txt open md" hidden={!@exp}>{Md.html(@it.text)}</div>
    <% else %>
    <div class={["f-card", @it.kind == "result" && "res"]} phx-click="pop" phx-value-id={@it.id} title="Open the full card">
    <%= cond do %>
    <% @hero -> %>
    <.kline it={@it} l={@l} /><div class="f-take">{@it.takeaway}</div><figure class="f-fig f-hero"><.img a={hd(@it.imgs)} it={@it} cls="f-himg" eager /></figure><div :if={length(@it.imgs) > 1} class="f-more-figs"><.img :for={a <- Enum.slice(@it.imgs, 1, 5)} a={a} it={@it} cls="f-mini" /></div><.extras list={Enum.drop(@it.imgs, 6) ++ @it.vids} it={@it} /><div :if={@it.text not in [nil, ""]} class="f-txt md">{Md.html(@it.text)}</div><.foot it={@it} />
    <% @it.figures != [] -> %>
    <div class="f-mo"><div><.kline it={@it} l={@l} /><div class="f-take">{@it.takeaway}</div><div :if={@it.text not in [nil, ""]} class="f-txt md">{Md.html(@it.text)}</div><.foot it={@it} /></div><figure class="f-fig"><.img :if={@it.imgs != []} a={hd(@it.imgs)} it={@it} /><a :if={@it.imgs == []} class="att" href={"/blob/#{hd(@it.vids)["blob"]}"} target="_blank">▶ video</a><button :if={length(@it.figures) > 1} type="button" class="f-n" phx-click="pop" phx-value-id={@it.id} title={"#{length(@it.figures) - 1} more — open in the viewer"}>+{length(@it.figures) - 1}</button></figure></div><.extras list={if @it.imgs != [], do: tl(@it.imgs) ++ @it.vids, else: Enum.drop(@it.vids, 1)} it={@it} />
    <% true -> %>
    <.kline it={@it} l={@l} /><div class="f-take">{@it.takeaway}</div><div :if={@it.text not in [nil, ""]} class="f-txt md">{Md.html(@it.text)}</div><.foot it={@it} />
    <% end %>
    </div>
    <% end %>
    </div>
    """
  end

  attr :it, :map, required: true
  attr :l, :string, required: true

  def kline(assigns) do
    ~H"""
    <div class="f-k"><span :if={@l != ""} class={"lv #{lc(@it)}"}>{@l}</span><time datetime={@it.at}>{hm(@it.at)}</time></div>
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
    <div class={["f-it res", @it.new && "new"]} data-id={@it.id}><div class="f-card res f-pin" phx-click="pop" phx-value-id={@it.id} title="Open the full card"><div class="f-mo pin"><div><div class="f-k"><span class="lv res">{if @it.kind == "result", do: "Key result", else: (lvl(@it) != "" && lvl(@it)) || "Pinned"}</span><time datetime={@it.at}>{hm(@it.at)}</time></div><div class="f-take">{@it.takeaway}</div><div class="f-foot"><span>{@it.status || ""}</span><span :if={length(@it.figures) > 1}>{length(@it.figures)} figures</span><span :if={@it.tables != []}>{plural(length(@it.tables), "table")}</span><span :if={@it.docs != []}>{plural(length(@it.docs), "document")}</span></div><details :if={@it.older_items != []} class="rp-old" data-no-pop><summary>supersedes {@it.supersedes} earlier</summary><ul><li :for={o <- @it.older_items}>{o.claim} <span class="muted">· {o.status}</span></li></ul></details></div><a :if={@it.thumb} class={["lb pinimg", @it.thumb.video && "vid"]} data-lightbox href={@it.thumb.view || @it.thumb.full} data-full={@it.thumb.full} data-caption={@it.thumb.caption || @it.takeaway} target="_blank"><img onerror={miss_js()} loading="eager" decoding="async" src={@it.thumb.src} alt="" /><span :if={@it.thumb.video} class="pv">▶</span></a></div></div></div>
    """
  end

  attr :it, :map, required: true
  attr :rows, :boolean, default: false

  @doc "The full card shown in the popup viewer (port of reports.py popup_card)."
  def popcard(assigns) do
    ~H"""
    <div class="p-card" data-pop-card data-title={@it.takeaway} data-id={@it.id}>
    <div class="p-k"><span :if={lvl(@it) != ""} class={"lv #{lc(@it)}"}>{lvl(@it)}</span><span :if={@it.status} class="chip">{@it.status}</span><time datetime={@it.at}>{md_hm(@it.at)}</time></div>
    <div class="p-take">{@it.takeaway}</div>
    <div :if={@it.imgs != []} class={["p-figs", length(@it.imgs) == 1 && "one"]}><figure :for={a <- @it.imgs}><.img a={a} it={@it} cls="p-img" /><figcaption :if={a["caption"]}>{a["caption"]}</figcaption></figure></div>
    <div :for={a <- @it.vids} class="p-vid"><video controls preload="metadata" src={"/blob/#{a["blob"]}"}></video><div :if={a["caption"]} class="small muted">{a["caption"]}</div></div>
    <div :if={@it.text not in [nil, ""]} class="p-txt md">{Md.html(@it.text)}</div>
    <div :for={tb <- @it.tables} class={["p-tabw f-tabw", @rows && "all"]}><div class="f-tabt">{tb.title || tb.caption || "table"}</div><table :if={tb.rows != []} class="f-tab"><thead><tr><th :for={c <- tb.columns}>{c["label"] || c}</th></tr></thead><tbody><tr :for={{row, i} <- Enum.with_index(tb.rows, 1)} class={i > 4 && "rp-xrow"}><td :for={v <- List.wrap(row)}>{if is_map(v), do: v["text"], else: v}</td></tr></tbody></table><button :if={length(tb.rows) > 4} type="button" class="f-morerows" phx-click="rows" phx-value-id={"pop:" <> @it.id}>{if @rows, do: "fewer rows", else: "+#{length(tb.rows) - 4} more rows"}</button></div>
    <div :if={@it.docs != []} class="f-docs"><span :for={a <- @it.docs} class="f-doc">{a["caption"] || get_in(a, ["meta", "name"]) || a["name"] || "file"}</span></div>
    <details :if={@it.older_items != []} class="rp-old" open><summary>supersedes {@it.supersedes} earlier</summary><ul><li :for={o <- @it.older_items}>{o.claim} <span class="muted">· {o.status}</span></li></ul></details>
    <p :if={@it.kind == "result"} class="small"><a href={"/r/#{@it.id}"}>result page →</a></p>
    </div>
    """
  end

  attr :c, :map, required: true
  attr :open, :boolean, default: false

  def claim(assigns) do
    ~H"""
    <div class={["rp-claim rp-chg", @open && "ev-open"]} data-rp-claim={@c.id}>
    <p class="rp-ctext">{@c.text}<em :if={@c.mark} class="rp-inf"> {@c.mark}</em><span :if={@c.result} class={"rp-rstate rs-#{@c.result.status}"}> · {@c.result.word}</span>
    <button :if={@c.evidence != [] || @c.confidence || @c.result} type="button" class="rp-ev" phx-click="ev" phx-value-id={@c.id} aria-expanded={to_string(@open)}>evidence ▸</button></p>
    <div :if={@c.evidence != [] || @c.confidence || @c.result} class="rp-evc small"><span :if={!@c.mark} class="chip">{@c.label}</span><span :if={@c.confidence} class="chip">confidence {@c.confidence}</span><%= for e <- @c.evidence do %><%= cond do %><% e["type"] == "result" -> %><a class="chip" href={"/r/#{e["ref"]}"}>result {e["ref"]}</a><% e["type"] == "commit" -> %><span class="chip mono">commit {String.slice(to_string(e["ref"]), 0, 9)}</span><% e["type"] == "paper" and String.starts_with?(to_string(e["ref"]), "http") -> %><a class="chip" href={e["ref"]} target="_blank" rel="noopener noreferrer nofollow">paper</a><% true -> %><span class="chip" title={e["ref"]}>{e["type"]} · {trunc(to_string(e["ref"]), 48)}</span><% end %><% end %><span :if={@c.result && @c.result.status != "unknown"} class="rp-racts"><a class="small" href={"/r/#{@c.result.id}"}>card</a></span></div>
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
    <div class="rp-msgs"><div :for={x <- @chat} class={["rp-msg", x.you && "you"]}><div class="rp-who tiny">{if x.you, do: "you", else: "session"}{if x.ts, do: " · #{hm(x.ts)}"}</div><div class="rp-mt">{trunc(x.text, 600)}</div></div><p :if={@chat == []} class="muted small">No messages yet.</p></div>
    <form class="rp-chatf" phx-submit="send"><label class="sr-only" for="rp-msg">Reply about report v{@rev}</label><textarea id="rp-msg" name="text" rows="1" placeholder={"Reply about v#{@rev}…"}></textarea><button class="btn sm primary">Send</button></form>
    </div>
    """
  end

  def st_label(s), do: Model.status_label(s)
end
