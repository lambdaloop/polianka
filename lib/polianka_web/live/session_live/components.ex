defmodule PoliankaWeb.SessionLive.Components do
  @moduledoc "Session page pieces (ports of _entry.html, _ask_card.html, _composer_mode.html, _status.html)."
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.SessionLive.{AskComponents, Md, Notes}

  @doc "DOM id of a transcript entry (stable: stream inserts with the same id update in place)."
  def entry_dom_id(%{_dom: d}) when is_binary(d), do: d
  def entry_dom_id(e), do: "e-" <> String.replace(to_string(g(e, :entry_id) || g(e, :id)), ~r/[^A-Za-z0-9_-]/, "_")

  attr :e, :map, required: true
  attr :id, :string, required: true
  attr :q, :boolean, default: true, doc: "quiet chat (manager): thinking closed, reports as one line"
  attr :me, :any, default: nil, doc: "this session's name: receiver of folded agent messages"
  attr :nid, :any, default: nil, doc: "this session's id: hub tool rows open their card popup"

  def entry(assigns) do
    assigns = entry_assigns(assigns)

    ~H"""
    <%= cond do %>
      <% @kind == "pend" -> %>
        <.pend_bubble e={@e} id={@id} text={@text} />
      <% @kind == "card" -> %>
        <.chat_card id={@id} c={@e} />
      <% @kind == "user" and elem(@hs, 0) == [] -> %>
        <div class="entry user" id={@id} data-ts={@ts}><div class="bubble"><div class="who tiny"><span class="wn">{who(@body)} · </span><time :if={@ts} class="muted lt" datetime={@ts} data-f="hm">{short_ts(@ts)}</time><span class="muted pend-state" title="the session's turn took this message"> · read</span></div>{Md.html(@text)}<.imgs list={g(@body, :images)} /><.atts list={g(@body, :attachments)} /></div></div>
      <% @kind == "user" -> %>
        <div class="entry hnotes" id={@id} data-ts={@ts}>
          <.note_entry :for={{nv, i} <- Enum.with_index(elem(@hs, 0))} id={"#{@id}-h#{i}"} ts={@ts} nv={nv} me={@me} />
          <div :if={elem(@hs, 1) != ""} class="entry user"><div class="bubble"><div class="who tiny"><span class="wn">{who(@body)} · </span><time :if={@ts} class="muted lt" datetime={@ts} data-f="hm">{short_ts(@ts)}</time></div>{Md.html(elem(@hs, 1))}<.atts list={g(@body, :attachments)} /></div></div>
        </div>
      <% @kind == "assistant_text" -> %>
        <div class="entry assistant" id={@id} data-ts={@ts}>{Md.html(@text)}<.imgs list={g(@body, :images)} /></div>
      <% @kind == "thinking" -> %>
        <details class="entry thinking" id={@id} data-ts={@ts} phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
          <summary>💭 <span class="tsum" data-tsum={PoliankaWeb.SessionLive.ThinkSum.dom_key(@text)}>{PoliankaWeb.SessionLive.ThinkSum.shown(@text)}</span></summary>
          <pre class="tfull">{@text}</pre>
        </details>
      <% @kind == "tool_call" -> %>
        <.tool_call e={@e} id={@id} ts={@ts} tool={@tool} text={@text} res={@res} nid={@nid} />
      <% @kind == "tool_result" and g(@e, :_folded) -> %>
        <span hidden class="entry folded" id={@id} data-call={g(@tool, :call_id)}></span>
      <% @kind == "tool_result" -> %>
        <.tool_result_row tool={@tool} id={@id} ts={@ts} body={@body} text={@text} />
      <% @kind == "model_change" -> %>
        <div class="entry divider mnr" id={@id} data-ts={@ts}>model → {@text}</div>
      <% @kind == "custom" and @ct == "polianka.report" -> %>
        <.report_line id={@id} ts={@ts} body={@body} text={@text} />
      <% @nv != nil -> %>
        <.note_entry id={@id} ts={@ts} nv={@nv} me={@me} />
      <% true -> %>
        <div class="entry divider" id={@id} data-ts={@ts}>{String.slice(@text, 0, 300)}</div>
    <% end %>
    """
  end

  attr :p, :map, required: true

  @doc "A pending composer bubble (not a transcript row): DOM id e-pend-<idem>, the same id as the browser's ghost."
  def pend_entry(assigns) do
    row = PoliankaWeb.SessionLive.Model.pend_row(assigns.p)
    assigns = assign(assigns, row: row, id: row._dom, text: cap_text(row.text))

    ~H"""
    <.pend_bubble e={@row} id={@id} text={@text} />
    """
  end

  attr :e, :any, default: nil
  attr :id, :any, default: nil
  attr :text, :any, default: nil

  defp pend_bubble(assigns) do
    assigns = assign(assigns, later: after_turn?(assigns.e))

    ~H"""
    <div class={["entry user pend", "pend-#{g(@e, :state)}", @later && "pend-after"]} id={@id} data-idem={g(@e, :idem)}><div class="bubble"><div :if={@later} class="pa-k tiny">⏭ After turn</div><div class="who tiny"><span class="wn">Lili · </span><time class="muted pend-state">{Polianka.Bubble.label(g(@e, :state) || :sending, g(@e, :mode))}</time></div>{Md.html(@text)}<.atts list={g(@e, :atts)} /><div :if={@later} class="pa-line tiny muted">sends when this turn ends · <button type="button" class="linkb" phx-click="edit_queued" title="Take the queued message back into the box to edit it">Edit</button> · <button type="button" class="linkb" phx-click="send_now" title="Send it now, into the running turn">Send now</button></div><span :if={Polianka.Bubble.resend?(g(@e, :state))} class="pend-acts"><button type="button" class="btn small" phx-click="resend" phx-value-idem={g(@e, :idem)}>Resend</button><button type="button" class="btn ghost small" phx-click="discard_pending" phx-value-idem={g(@e, :idem)}>Discard</button></span></div></div>
    """
  end

  # a follow-up still waiting for the turn to end (the composer's After turn chip moved here)
  defp after_turn?(e),
    do:
      to_string(g(e, :mode)) == "follow_up" and
        to_string(g(e, :state) || "sending") in ["sending", "queued", "delivered"]

  attr :tool, :any, default: nil
  attr :id, :any, default: nil
  attr :ts, :any, default: nil
  attr :body, :any, default: nil
  attr :text, :any, default: nil

  defp tool_result_row(assigns) do
    ~H"""
    <details class={"entry tool #{if g(@tool, :is_error), do: "err", else: "ok"}"} id={@id} data-ts={@ts} data-call={g(@tool, :call_id)} data-fold phx-hook="Fold" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <summary><span class="ticon" aria-hidden="true">{if g(@tool, :is_error), do: "✕", else: "✓"}</span><span class="tname">{g(@tool, :name) || "tool"}</span><span class="targs"></span></summary>
      <.imgs list={g(@body, :images)} />
      <.tres :if={@text != ""} out={@text} />
    </details>
    """
  end

  defp entry_assigns(assigns) do
    e = assigns.e
    body = g(e, :body) || %{}
    kind = to_string(g(e, :kind))
    text = cap_text(to_string(g(body, :text) || g(e, :text) || ""))
    tool = g(body, :tool) || g(e, :tool) || %{}
    ct = g(body, :custom_type) || g(e, :custom_type)

    assign(assigns,
      kind: kind,
      text: text,
      tool: tool,
      ct: ct,
      body: body,
      ts: g(body, :ts) || g(e, :ts),
      res: g(e, :_res),
      nv:
        if(kind in ["custom", "system", "compaction"] and ct != "polianka.report",
          do: Notes.view(kind, ct, text) |> with_ref(g(body, :ref))
        ),
      hs: if(kind == "user", do: Notes.user_split(text, body, g(e, :entry_id) || g(e, :id)))
    )
  end

  # TS render.ago / util.age_str: 42s, 7m, 3h07m, 2d + " ago".
  defp job_ago(ts) do
    with true <- is_binary(ts), {:ok, dt, _} <- DateTime.from_iso8601(ts) do
      s = max(0, DateTime.diff(DateTime.utc_now(), dt))

      a =
        cond do
          s < 60 -> "#{s}s"
          s < 3600 -> "#{div(s, 60)}m"
          s < 86400 -> "#{div(s, 3600)}h#{String.pad_leading("#{div(rem(s, 3600), 60)}", 2, "0")}m"
          true -> "#{div(s, 86400)}d"
        end

      a <> " ago"
    else
      _ -> ""
    end
  end

  @doc false
  def who(body), do: if(g(body, :via) == "tui", do: "Lili · TUI", else: "Lili")

  def short_ts(ts) do
    case DateTime.from_iso8601(to_string(ts)) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%H:%M")
      _ -> ""
    end
  end

  attr :list, :any, default: nil

  @doc "Images a transcript entry carries (body.images: [%{blob, mime}]), inline thumbnails opening the original."
  def imgs(assigns) do
    assigns = assign(assigns, :shas, img_shas(assigns.list))

    ~H"""
    <div :if={@shas != []} class="timgs">
      <a :for={sha <- @shas} href={"/blob/#{sha}"} target="_blank" rel="noopener" data-no-pop><img src={"/blob/#{sha}/d/thumb480"} loading="lazy" decoding="async" alt="image" /></a>
    </div>
    """
  end

  defp img_shas(l) when is_list(l) do
    for im <- l,
        is_map(im),
        sha = g(im, :blob) || g(im, :sha),
        is_binary(sha),
        Regex.match?(~r/^[0-9a-f]{16,128}$/, sha),
        do: sha
  end

  defp img_shas(_), do: []

  attr :list, :any, default: nil

  @doc """
  What Lili attached to her message (body.attachments: [%{sha256, name, bytes, mime}]): images as fixed-size
  thumbnails that open the lightbox, other files as a chip with name and size that opens (PDF, text) or
  downloads under its own name. The boxes have fixed sizes, so a thumbnail loading never moves the chat.
  """
  def atts(assigns) do
    {ims, files} = Enum.split_with(att_list(assigns.list), &String.starts_with?(&1.mime, "image/"))
    assigns = assign(assigns, ims: ims, files: files)

    ~H"""
    <div :if={@ims != []} class="timgs tatt">
      <a :for={a <- @ims} href={"/blob/#{a.sha}"} target="_blank" rel="noopener" data-no-pop title={a.name}><img src={"/blob/#{a.sha}/d/thumb480"} width="120" height="120" loading="lazy" decoding="async" alt={a.name} /></a>
    </div>
    <div :if={@files != []} class="tfiles">
      <a :for={a <- @files} class="tfile" href={"/blob/#{a.sha}"} target="_blank" rel="noopener" data-no-pop download={if(not a.inline, do: a.name)} title={a.name}><span class="tf-ic" aria-hidden="true">{a.ic}</span><span class="tf-n">{a.name}</span><span class="tf-s">{a.size}</span></a>
    </div>
    """
  end

  @inline_mimes ~w(application/pdf text/plain)

  defp att_list(l) when is_list(l) do
    for a <- Enum.take(l, 20), is_map(a), sha = g(a, :sha256), is_binary(sha), Regex.match?(~r/^[0-9a-f]{64}$/, sha) do
      mime = to_string(g(a, :mime) || "")
      name = to_string(g(a, :name) || "")

      %{
        sha: sha,
        mime: mime,
        name: if(name == "", do: String.slice(sha, 0, 12), else: name),
        size: PoliankaWeb.Uploads.human(g(a, :bytes)),
        inline: mime in @inline_mimes,
        ic: if(mime == "application/pdf", do: "PDF", else: "FILE")
      }
    end
  end

  defp att_list(_), do: []

  @tres_lines 24

  @doc """
  A tool output: the first #{@tres_lines} lines show, "Show all (N lines)" lifts the cap (TS livemd tresfoot); the
  choice (and the Raw choice of a markdown arg) survives a re-render (H27, `Hooks.Fold` + the toggles in modal.js).
  """
  attr :out, :string, required: true
  attr :src, :string, default: nil

  def tres(assigns) do
    {shown, cut} = dom_cut(assigns.out, assigns.src)
    assigns = assign(assigns, n: assigns.out |> String.split("\n") |> length(), shown: shown, cut: cut)

    ~H"""
    <pre class="tres">{@shown}</pre><div :if={@n > 24 or @cut} class="tcfoot tresfoot"><button type="button" class="tcbtn" data-tres-all data-lines={@n} data-src={@cut && @src}>Show all ({@n} lines)</button></div>
    """
  end

  # an output with a way to fetch it whole puts only its first @tres_dom chars in the page; "Show all" loads the rest
  @tres_dom 8_000
  defp dom_cut(t, src) when is_binary(src) and byte_size(t) > @tres_dom, do: {String.slice(t, 0, @tres_dom), true}
  defp dom_cut(t, _), do: {cap(t), false}

  defp cap(t) when byte_size(t) > 400_000,
    do: String.slice(t, 0, 200_000) <> "\n… (#{String.length(t) - 200_000} more chars)"

  defp cap(t), do: t

  attr :id, :string, required: true
  attr :ts, :any
  attr :tool, :map
  attr :text, :string
  attr :res, :any
  attr :pop, :any, default: nil
  attr :src, :any, default: nil

  defp tool_row(assigns) do
    res = assigns.res
    rtool = res && (g(g(res, :body) || %{}, :tool) || %{})
    err = !!(rtool && g(rtool, :is_error))
    args = g(assigns.tool, :args)
    name = g(assigns.tool, :name) || "tool"

    assigns =
      assign(assigns,
        err: err,
        cls:
          cond do
            err -> "err"
            res -> "ok"
            true -> "running"
          end,
        name: name,
        key: Notes.tool_key(name, args, g(assigns.tool, :args_summary) || assigns.text),
        argv: tool_argv(name, args),
        out: res && to_string(g(g(res, :body) || %{}, :text) || ""),
        outc: res && Notes.tool_outcome(name, g(g(res, :body) || %{}, :text), err),
        rimgs: res && g(g(res, :body) || %{}, :images)
      )

    ~H"""
    <details class={"entry tool #{@cls}"} id={@id} data-ts={@ts} data-call={g(@tool, :call_id)} data-fold phx-hook="Fold" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <summary><span class="ticon" aria-hidden="true">{case @cls do
            "err" -> "✕"
            "ok" -> "✓"
            _ -> "›"
          end}</span><span :if={!@pop} class="tname">{@name}</span><span :if={!@pop} class="targs">{@key}</span><span :if={@pop} class="tpop" data-pop={@pop} title="Open the card"><span class="tname">{@name}</span><span class="targs">{@key}</span><span class="tpop-ic" aria-hidden="true">↗</span></span><span :if={@outc} class={"tout#{if String.starts_with?(@outc, "✕"), do: " terr"}"} title={@outc}>→ {@outc}</span><span :if={!@res} class="tlive" id={"#{@id}-live"} phx-hook="ToolElapsed" data-since={@ts} phx-update="ignore"></span><span class="sr-only">{if @res, do: "done", else: "running"}</span></summary>
      <.argv_view :if={@argv} argv={@argv} />
      <.imgs list={@rimgs} />
      <.tres :if={@out && @out != ""} out={@out} src={@src} />
    </details>
    """
  end

  attr :e, :any, required: true
  attr :id, :any, required: true
  attr :ts, :any, default: nil
  attr :tool, :any, required: true
  attr :text, :any, default: nil
  attr :res, :any, default: nil
  attr :nid, :any, default: nil

  defp tool_call(assigns) do
    ~H"""
    <.tool_row :if={!g(@e, :_job)} id={@id} ts={@ts} tool={@tool} text={@text} res={@res} pop={tool_pop(@nid, @e, @tool)} src={tool_full(@nid, @e)} />
    <div :if={j = g(@e, :_job)} id={@id} style="display:contents"><.tool_row id={"#{@id}-t"} ts={@ts} tool={@tool} text={@text} res={@res} pop={tool_pop(@nid, @e, @tool)} src={tool_full(@nid, @e)} /><div class="entry xcard status mnr st-working"><PoliankaWeb.Sidebar.icon name="job" class="icon xc-ic j-working" /><span>Job <a href={"/watches/#{j.id}"}>{j.name}</a> started</span><time class="tiny muted">{job_ago(j.at)}</time></div></div>
    """
  end

  attr :argv, :any, required: true

  defp argv_view(assigns) do
    ~H"""
    <div class="targv">
      <%= case @argv do %>
        <% {:md, t} -> %><div class="tmsg md" data-tc-md>{Md.html(t)}</div><pre class="tcall" data-tc-src hidden>{t}</pre><div class="tcfoot"><button type="button" class="tcbtn" data-tc-raw aria-pressed="false">Raw</button></div>
        <% {:code, t} -> %><pre class="tcall">{t}</pre>
        <% {:compress, kv, sums} -> %>
          <div :if={kv != []} class="tdet tkv"><span :for={{k, v} <- kv} class="tkvi"><span class="tdk">{k}</span>{v} </span></div>
          <div :for={{label, t} <- sums} class="tmsg md tsum"><div :if={label} class="tdk">{label}</div>{Md.html(t)}</div>
        <% {:json, t} -> %><pre class="tcall tjson">{t}</pre>
      <% end %>
    </div>
    """
  end

  @doc "URL of the whole tool call (its output uncut), or nil: a tool output over the DOM cut loads from it on Show all."
  def tool_full(nid, e) do
    eid = g(e, :entry_id) || g(e, :id)
    if is_binary(nid) and eid not in [nil, ""], do: "/frag/toolcall/#{nid}/#{eid}"
  end

  @doc "Card popup URL for a hub tool call (hub_spawn, hub_send, contact_parent, hub_action), or nil."
  def tool_pop(nid, e, tool) do
    eid = g(e, :entry_id) || g(e, :id)

    if is_binary(nid) and eid not in [nil, ""] and g(tool, :name) in PoliankaWeb.ToolCardController.tools(),
      do: "/frag/toolcard/#{nid}/#{eid}"
  end

  defp tool_argv(name, %{} = a) do
    multi = fn s -> is_binary(s) and (String.contains?(String.trim(s), "\n") or String.length(s) > 160) end

    cond do
      is_binary(a["command"]) and multi.(a["command"]) -> {:code, a["command"]}
      name in ["ipython", "python"] and multi.(a["code"]) -> {:code, a["code"]}
      name in ["hub_send", "contact_parent"] and multi.(a["message"] || a["text"]) -> {:md, a["message"] || a["text"]}
      name == "write" and is_binary(a["content"]) -> {:code, a["content"]}
      name == "compress" -> compress_argv(a)
      map_size(Map.drop(a, ["intent"])) > 0 -> {:json, pretty_args(Polianka.ContextRef.strip_deep(a))}
      true -> nil
    end
  end

  defp tool_argv(_, _), do: nil

  # compress: the fold summary (or each range's) as markdown, start/end and the fold id as chips
  defp compress_argv(a) do
    kv = for k <- ["start", "end", "fold_id", "intent"], is_binary(a[k]) or is_integer(a[k]), do: {k, to_string(a[k])}
    ranges = if is_list(a["ranges"]), do: Enum.filter(a["ranges"], &is_map/1), else: []

    own =
      case Enum.find([a["summary"], a["content"]], &is_binary/1) do
        nil -> []
        s -> [{nil, Polianka.ContextRef.strip(s)}]
      end

    sums =
      own ++
        for(
          r <- ranges,
          is_binary(r["summary"]),
          do: {"#{r["start"]} → #{r["end"]}", Polianka.ContextRef.strip(r["summary"])}
        )

    if kv == [] and sums == [], do: {:json, pretty_args(a)}, else: {:compress, kv, sums}
  end

  @doc "Args as indented JSON, with string newlines kept as real line breaks (readable long args)."
  def pretty_args(a), do: pj(a, "")

  defp pj(m, _) when is_map(m) and map_size(m) == 0, do: "{}"

  defp pj(m, i) when is_map(m) do
    j = i <> "  "

    body =
      m
      |> Enum.sort_by(&to_string(elem(&1, 0)))
      |> Enum.map(fn {k, v} -> j <> JSON.encode!(to_string(k)) <> ": " <> pj(v, j) end)

    "{\n" <> Enum.join(body, ",\n") <> "\n" <> i <> "}"
  end

  defp pj([], _), do: "[]"

  defp pj(l, i) when is_list(l) do
    j = i <> "  "
    "[\n" <> Enum.map_join(l, ",\n", &(j <> pj(&1, j))) <> "\n" <> i <> "]"
  end

  defp pj(s, _) when is_binary(s), do: s |> JSON.encode!() |> String.replace("\\n", "\n")
  defp pj(x, _) when is_number(x) or is_boolean(x) or is_nil(x), do: JSON.encode!(x)
  defp pj(x, _), do: inspect(x)

  attr :id, :string, required: true
  attr :ts, :any
  attr :body, :map
  attr :text, :string

  defp report_line(assigns) do
    items = (g(g(assigns.body, :report) || %{}, :items) || []) |> Enum.filter(&is_map/1)
    assigns = assign(assigns, items: items)

    ~H"""
    <div class="entry rcards" id={@id} data-ts={@ts}>
      <%= if @items == [] do %>
        <span class="rq-t">{Notes.preview(@text, 1, 300)}</span>
      <% end %>
      <PoliankaWeb.ReportLive.Components.chat_item :for={r <- @items} it={PoliankaWeb.ReportCard.item(r)} from={g(r, :name)} />
    </div>
    """
  end

  # a trace row links its session: the custom entry's ref is the session the trace names
  defp with_ref(%{kind: :trace} = nv, ref) when is_binary(ref), do: Map.put(nv, :node, ref)
  defp with_ref(nv, _), do: nv

  attr :id, :string, required: true
  attr :ts, :any
  attr :nv, :map
  attr :me, :any, default: nil

  defp note_entry(assigns) do
    nv = assigns.nv
    assigns = if nv[:from], do: assign(assigns, nv: %{nv | label: "#{nv.from} → #{assigns.me || "you"}"}), else: assigns

    ~H"""
    <%= case @nv.kind do %>
      <% :hidden -> %>
        <div class="entry mnr-dup" id={@id} hidden></div>
      <% :trace -> %>
        <div class="entry trace xrow" id={@id} data-ts={@ts} phx-click={Phoenix.LiveView.JS.toggle_class("x-open")}><span class="tr-in"><span class="tr-to">you → <a :if={@nv[:node]} class="tr-who" href={"/n/#{@nv[:node]}"}>{@nv.who}</a><span :if={!@nv[:node]} class="tr-who">{@nv.who}</span>:</span> <span class="tr-t">{@nv.text}</span></span></div>
      <% :ctx -> %>
        <details class="entry ctxsum mnr" id={@id} data-ts={@ts} data-fold phx-hook="Fold" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
          <summary><span class="cn-chev cs-chev" aria-hidden="true"></span><span class="cs-ic mnr-ic" aria-hidden="true">≡</span><span class="cs-t">{@nv.label}</span><span :if={@nv.sub != ""} class="cs-sub">{@nv.sub}</span><span class="cs-n">{@nv.chars} chars</span><span class="cs-prev">{@nv.preview}</span></summary>
          <div class="md cs-body">{Md.html(@nv.text)}</div>
        </details>
      <% :cmd -> %>
        <details class="entry tool ok" id={@id} data-ts={@ts} data-fold phx-hook="Fold" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
          <summary><span class="ticon" aria-hidden="true">$</span><span class="tname">bash</span><span class="targs">{@nv.label}</span></summary>
          <pre :if={@nv.text != ""} class="tres">{@nv.text}</pre>
        </details>
      <% :note -> %>
        <.fold entry id={@id} ts={@ts} k="note" icon="✉" badge={@nv.label} title={Notes.preview(@nv.text, 1, 140)} open={!!@nv[:lili]}>
          <div class="md cn-body">{Md.html(@nv.text)}</div>
        </.fold>
      <% :minor -> %>
        <%= if @nv.exp do %>
          <details class={"entry mnr mnr-#{@nv.k}#{if @nv.err, do: " mnr-err"}"} id={@id} data-ts={@ts} data-fold phx-hook="Fold" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
            <summary><span class="mnr-ic" aria-hidden="true">{@nv.icon}</span><span class="mnr-s">{@nv.label} · {@nv.summary}</span><span class="mnr-n"></span></summary>
            <div class="mnr-d"><%= if @nv.raw do %><pre>{@nv.text}</pre><% else %><div class="md">{Md.html(@nv.text)}</div><% end %></div>
          </details>
        <% else %>
          <div class={"entry mnr xrow mnr-#{@nv.k}"} id={@id} data-ts={@ts} phx-click={Phoenix.LiveView.JS.toggle_class("x-open")}><span class="mnr-ic" aria-hidden="true">{@nv.icon}</span><span class="mnr-s">{@nv.label} · {@nv.summary}</span><div :if={is_binary(@nv[:text]) and @nv.text != "" and @nv.text != @nv.summary} class="mnr-x md">{Md.html(@nv.text)}</div></div>
        <% end %>
    <% end %>
    """
  end

  @doc "Plain-text paragraphs (pending / partial bubbles)."
  def para(text), do: Md.html(text)

  @doc "The open ask with its answer buttons (see `PoliankaWeb.SessionLive.AskComponents.ask_card/1`)."
  defdelegate ask_card(assigns), to: AskComponents

  @doc "A decided ask as one muted line (see `PoliankaWeb.SessionLive.AskComponents.ask_outcome/1`)."
  defdelegate ask_outcome(assigns), to: AskComponents

  attr :id, :string, required: true
  attr :c, :map, required: true

  @doc "An inline chat card (pseudo entry from `PoliankaWeb.Read.Timeline.cards/4`), placed at its time."
  def chat_card(assigns) do
    c = assigns.c
    row = c.row

    assigns =
      assign(assigns,
        type: c._card,
        row: row,
        from: c.from,
        ts: c.ts,
        open: c._card == :ask and PoliankaWeb.Read.Timeline.status(row) == "open"
      )

    ~H"""
    <div class={"entry ccard ccard-#{@type}"} id={@id} data-ts={@ts}>
      <%= case @type do %>
        <% :ask -> %>
          <.fold :if={@open} id={"#{@id}-f"} k="ask" icon="" badge={PoliankaWeb.Read.Timeline.kicker(PoliankaWeb.Read.Timeline.kind(@row), true)} title={to_string(g(@row, :takeaway) || g(@row, :question) || "")} open={true}>
            <.ask_card a={@row} from={@from} dom="cask" />
          </.fold>
          <.ask_outcome :if={!@open} a={@row} from={@from} dom="caskd" />
        <% :grant -> %>
          <.grant_row row={@row} from={@from} />
        <% :report -> %>
          <PoliankaWeb.ReportLive.Components.chat_item it={PoliankaWeb.ReportCard.item(@row)} />
        <% :item -> %>
          <.item_row id={@id} row={@row} from={@from} />
        <% :update -> %>
          <div class={["mnr cline update", @row.upd.bad && "upd-bad", !@row.upd.bad && "muted"]} phx-click="pop" phx-value-id={@row.id} role="button" tabindex="0"><span class="mnr-ic" aria-hidden="true">⟳</span><span class="mnr-s">{@row.upd.text}<span :if={@row.upd.n > 1}> ×{@row.upd.n}</span></span></div>
        <% :note -> %>
          <div class={["mnr cline note muted", String.starts_with?(to_string(@row[:text]), to_string(@row.takeaway)) && "nt-rep"]} data-xtoggle phx-click={Phoenix.LiveView.JS.toggle_class("x-open") |> Phoenix.LiveView.JS.toggle_attribute({"aria-expanded", "true", "false"})} role="button" tabindex="0" aria-expanded="false"><span class="mnr-ic" aria-hidden="true">✎</span><span class="mnr-s"><span :if={@from} class="fd-who">{@from}</span> <span class="nt-tk">{@row.takeaway}</span><span :if={@row[:text] not in [nil, ""] and @row[:text] != @row.takeaway} class="nt-full">{@row[:text]}</span></span><button type="button" class="nt-open" phx-click="pop" phx-value-id={@row.id} aria-label="Open the full card" title="Open the full card">↗</button></div>
        <% :done -> %>
          <.done_row row={@row} from={@from} />
        <% _ -> %>
      <% end %>
    </div>
    """
  end

  defp grant_row(assigns) do
    {verb, what, via} = PoliankaWeb.Read.Timeline.grant_line(assigns.row)
    assigns = assign(assigns, verb: verb, what: what, via: via)

    ~H"""
    <div class={"mnr cline xrow grant-#{@verb} muted"} phx-click={Phoenix.LiveView.JS.toggle_class("x-open")}><span class="mnr-ic" aria-hidden="true">🔑</span><span class="mnr-s">{@from || "session"} · {@verb} <code>{@what}</code><span :if={@via}> · via {@via}</span></span><button :if={@verb == "granted" and g(@row, :policy_id) && !g(@row, :revoked_at)} type="button" class="btn ghost tiny grant-rv" phx-click="revoke" phx-value-policy={g(@row, :policy_id)} phx-value-topic={g(@row, :topic)} phx-target="#sx" data-confirm="Revoke this standing grant?">Revoke</button></div>
    """
  end

  defp item_row(assigns) do
    ~H"""
    <%= if folds?(@row) do %>
      <.fold id={"#{@id}-f"} k={"card #{PoliankaWeb.ReportLive.Components.lc(@row)}#{if @row.key, do: " key"}"} icon={if @row.key, do: "★", else: "◆"} badge={PoliankaWeb.ReportLive.Components.lvl(@row)} title={@row.takeaway} who={@from} open={true}>
        <PoliankaWeb.ReportLive.Components.chat_item it={Map.put(@row, :full, true)} from={@from} />
      </.fold>
    <% else %>
      <PoliankaWeb.ReportLive.Components.chat_item it={@row} from={@from} />
    <% end %>
    """
  end

  defp done_row(assigns) do
    ~H"""
    <div class="mnr cline xrow done muted" phx-click={Phoenix.LiveView.JS.toggle_class("x-open")}><span class="mnr-ic" aria-hidden="true">✔</span><span class="mnr-s"><a href={"/n/#{g(@row, :id)}"}>{@from}</a> completed<span :if={o = g(@row, :outcome)}> · {if is_binary(o), do: o, else: g(o, :summary) || g(o, :text) || "done"}</span></span></div>
    """
  end

  # the session page folds every card; the manager chat shows key results (answer claims) as open cards and other claims as one folded line
  defp folds?(it), do: it[:kind] not in ["report", "result"] and (it[:full] == true or not (it[:key] == true))

  attr :id, :string, required: true
  attr :ts, :any, default: nil
  attr :k, :string, default: "card", doc: "kind class suffix (fold-<k>)"
  attr :icon, :string, default: "▸"
  attr :badge, :string, default: ""
  attr :who, :any, default: nil
  attr :title, :string, default: ""

  attr :open, :boolean,
    default: false,
    doc: "open by default (cards waiting on Lili); the browser session remembers each toggle"

  attr :entry, :boolean, default: false, doc: "top-level transcript entry (gets the .entry class)"
  slot :inner_block, required: true

  @doc """
  A foldable card: folded it is one line (type badge + takeaway), a click on the line toggles it. The open
  state is per card and survives re-renders (ignore_attributes) and reloads in this browser session
  (`Hooks.Fold` in modal.js, sessionStorage). Same look as the folded agent messages (`.mnr`).
  """
  def fold(assigns) do
    ~H"""
    <details class={["mnr fold", "fold-#{@k}", @entry && "entry"]} id={@id} data-ts={@ts} data-fold phx-hook="Fold" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])} open={@open}>
      <summary><span :if={@icon != ""} class="mnr-ic" aria-hidden="true">{@icon}</span><span :if={@badge != ""} class="fd-b">{@badge}</span><span :if={@who} class="fd-who">{@who}</span><span class="mnr-s">{@title}</span></summary>
      <div class="fd-body">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  attr :s, :map, required: true
  attr :stopping, :boolean, default: false, doc: "Stop was pressed and the turn has not ended yet"

  @doc "The composer's buttons: Send; while the agent works Steer (Enter), After turn (Alt+Enter) and Stop (Esc)."
  def composer_mode(assigns) do
    assigns = assign(assigns, working: working?(assigns.s))

    ~H"""
    <div class="row cmode" id={"cmode-#{g(@s, :id)}"}>
      <%= if @working do %>
        <button type="button" class={["btn danger cstop", @stopping && "stopping"]} data-stop phx-click="abort" title={if @stopping, do: "Stopping the current turn…", else: "Stop the current turn now (Esc)"} aria-label={if @stopping, do: "Stopping", else: "Stop"} aria-busy={to_string(@stopping)}>{if @stopping, do: "Stopping…", else: "■"}</button>
        <button class="btn" data-later name="as" value="follow_up" title="Send it after the current turn (Alt+Enter)">After turn</button>
        <button class="btn primary" data-send name="as" value="steer" title="Steer the current turn (Enter)">Steer</button>
      <% else %>
        <button class="btn primary" data-send name="as" value="send" title="Send (Enter)">Send</button>
      <% end %>
    </div>
    """
  end

  attr :s, :map, required: true
  attr :queued, :list, default: [], doc: "follow-ups waiting for the turn to end (SessionLive.queued/1)"

  @doc """
  Above the composer box: a status line only while the agent works ("Working · 3 min"; the minutes tick in `Hooks.Elapsed`).
  Queued After-turn messages show as their own bubble at the end of the chat (Edit, Send now).
  """
  def composer_status(assigns) do
    assigns = assign(assigns, working: working?(assigns.s), id: g(assigns.s, :id))

    ~H"""
    <div :if={@working} class="cstat" id={"cstat-#{@id}"} phx-hook="Elapsed" data-key={"turn:#{@id}"} role="status">
      <span class="cs-dot" aria-hidden="true"></span><b>Working</b><span class="cs-el" data-elapsed></span>
    </div>
    """
  end

  @doc false
  def working?(s), do: (live_status(g(s, :id)) || to_string(g(s, :status))) in ["working", "claimed"]

  @doc false
  # {:starting, since} while the session comes up; {:failed, reason} once its start failed before any turn ended
  def start_state(s) do
    case to_string(g(s, :status) || "") do
      "starting" -> {:starting, g(s, :last_activity_at)}
      "errored" -> {:failed, g(s, :status_detail)}
      _ -> nil
    end
  end

  @doc "The one chat row while a session comes up (Starting up…, elapsed after 5 s) or after its start failed."
  def start_row(assigns) do
    assigns = assign(assigns, st: start_state(assigns.s))

    ~H"""
    <%= case @st do %>
      <% {:starting, since} -> %>
        <div class="entry start" id={"start-#{@nid}"} role="status" aria-live="polite"><span class="ticon" aria-hidden="true">›</span><span>Starting up…</span><span class="tlive" id={"start-#{@nid}-t"} phx-hook="StartElapsed" data-since={since} phx-update="ignore"></span></div>
      <% {:failed, reason} -> %>
        <div class="entry start err" id={"start-#{@nid}"} role="alert"><span class="ticon" aria-hidden="true">✕</span><span>Couldn't start the session</span><span :if={reason} class="tout terr" title={reason}>→ {reason}</span></div>
      <% nil -> %>
    <% end %>
    """
  end

  # the row status can lag (swarm waits): a Session.Server on this edge says what the turn is doing now
  # one render asks twice (buttons and status line) and a busy session server answers late:
  # remember the answer for a moment
  @live_status_ttl_ms 250

  @doc false
  def live_status(id) when is_binary(id) do
    now = System.monotonic_time(:millisecond)

    case Process.get({:live_status, id}) do
      {at, v} when now - at < @live_status_ttl_ms ->
        v

      _ ->
        v = ask_live_status(id)
        Process.put({:live_status, id}, {now, v})
        v
    end
  end

  def live_status(_), do: nil

  defp ask_live_status(id) do
    case Registry.lookup(Polianka.Registry, {:session, id}) do
      [{pid, _} | _] ->
        try do
          case :gen_statem.call(pid, :info, 100) do
            %{status: st} when st in [:working, :waiting_ask, :foreign_turn] -> "working"
            %{status: st} when is_atom(st) and st != nil -> to_string(st)
            _ -> nil
          end
        catch
          _, _ -> nil
        end

      _ ->
        nil
    end
  end

  attr :s, :map, required: true
  attr :root, :boolean, default: false
  attr :topic, :any, default: nil, doc: "topic row (its archived_at), when the page has it"

  @doc "Archived chips in the session header (TS _status.html): the topic's and the session's own."
  def archived_chips(assigns) do
    s = assigns.s || %{}
    t = assigns.topic || %{}
    tarch = present?(g(s, :topic_archived)) or (assigns.root and present?(g(t, :archived_at) || g(t, :archived)))
    assigns = assign(assigns, tarch: tarch, sarch: not assigns.root and present?(g(s, :archived_at)))

    ~H"""
    <span :if={@tarch} class="chip arch" title="hidden from the sidebar, home and pickers">archived</span>
    <span :if={@sarch} class="chip arch" title="hidden from the tree, the manager's chat and Needs you">archived</span>
    """
  end

  attr :t, :map, required: true, doc: "Read.spawn_task/1 map (task, done_when, access, mode, role, model, title)"
  attr :nid, :string, required: true
  attr :node, :any, default: nil

  @doc "The session's task, pinned at the top of its chat: a few lines collapsed, the full task text on tap."
  def task_card(assigns) do
    assigns = task_assigns(assigns)

    ~H"""
    <details class="tcard" id={"tcard-#{@nid}"} phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <summary>
        <div class="tc-h"><span class="tc-k">Task</span><b class="tc-ti">{@title}</b><span class="tc-from">from Lili</span><time :if={@at} class="tc-at lt" datetime={@at} data-f="wd">{short_ts(@at)}</time><span class="tc-tap">Full task ▾</span></div>
        <div :if={@goal} class="tc-goal">{@goal}</div>
        <ul :if={@dw_short != []} class="tc-dw"><li :for={d <- @dw_short}>☐ {d}</li><li :if={@dw_more > 0} class="tc-more">+{@dw_more} more</li></ul>
        <div :if={@acc} class="tc-acc">{@acc}</div>
      </summary>
      <div class="tc-body">
        <div :if={@meta != ""} class="tc-meta">{@meta}</div>
        <div class="md">{Md.html(@t["task"])}</div>
        <div :if={@dw != []} class="tc-sub">Done when</div>
        <ul :if={@dw != []} class="tc-dw full"><li :for={d <- @dw}>☐ {d}</li></ul>
        <div :if={@acc} class="tc-sub">Access</div>
        <div :if={@acc} class="tc-acc full">{@acc}</div>
      </div>
    </details>
    """
  end

  @task_node_keys %{"mode" => :mode, "role" => :role, "model" => :model, "title" => :title}

  defp task_assigns(assigns) do
    t = assigns.t
    n = assigns.node || %{}
    f = fn k -> t[k] || g(n, Map.fetch!(@task_node_keys, k)) end
    dw = t["done_when"] |> List.wrap() |> Enum.map(&dw_text/1) |> Enum.reject(&(&1 == ""))

    meta =
      [f.("mode") || "session", f.("role"), PoliankaWeb.Components.StartCard.model_short(f.("model"))]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" · ")

    assign(assigns,
      title: f.("title") || g(n, :name),
      goal: goal_line(t["task"]),
      meta: meta,
      at: t["at"],
      dw: dw,
      dw_short: Enum.take(dw, 3),
      dw_more: max(length(dw) - 3, 0),
      acc: access_text(t["access"] || g(n, :access))
    )
  end

  defp dw_text([t | _]), do: to_string(t)
  defp dw_text(%{"text" => t}), do: to_string(t)
  defp dw_text(t) when is_binary(t), do: t
  defp dw_text(_), do: ""

  # first prose line of the task (headings like "## Task" skipped), clipped to one row's worth
  @doc false
  def goal_line(nil), do: nil

  def goal_line(task) do
    task
    |> to_string()
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(
      &(&1 == "" or String.starts_with?(&1, "#") or
          (String.starts_with?(&1, "[") and String.contains?(&1, "polianka task")))
    )
    |> List.first()
    |> case do
      nil -> nil
      l -> l |> String.replace(~r/^(Goal:|[-*]\s+)/, "") |> String.trim() |> clip(200)
    end
  end

  defp clip(s, n), do: if(String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s)

  defp access_text(a) when is_map(a) and map_size(a) > 0 do
    Polianka.Root.Access.access_line(a)
  rescue
    _ -> nil
  end

  defp access_text(a) when is_binary(a) and a != "" do
    case JSON.decode(a) do
      {:ok, m} when is_map(m) -> access_text(m)
      _ -> a
    end
  end

  defp access_text(_), do: nil

  defp present?(v), do: v not in [nil, "", false, 0]

  # a very long message is stored and sent whole; the page shows its first 100 KB so it stays responsive
  defp cap_text(t) when is_binary(t) and byte_size(t) > 100_000 do
    head = valid_head(binary_part(t, 0, 100_000))
    more = byte_size(t) - byte_size(head)
    head <> "\n\n… #{more} more bytes are not shown on this page, the message itself is complete"
  end

  defp cap_text(t), do: t

  defp valid_head(b) do
    if String.valid?(b) or b == "", do: b, else: valid_head(binary_part(b, 0, byte_size(b) - 1))
  end
end
