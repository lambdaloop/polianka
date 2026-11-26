defmodule PoliankaWeb.SessionLive.Components do
  @moduledoc "Session page pieces (ports of _entry.html, _ask_card.html, _composer_mode.html, _status.html)."
  use Phoenix.Component
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.SessionLive.{Md, Notes}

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
        <div class="entry user" id={@id} data-ts={@ts}><div class="bubble"><div class="who tiny">{who(@body)}<time :if={@ts} class="muted" datetime={@ts}> · {short_ts(@ts)}</time><span class="muted pend-state" title="the session's turn took this message"> · read</span></div>{Md.html(@text)}<.imgs list={g(@body, :images)} /></div></div>
      <% @kind == "user" -> %>
        <div class="entry hnotes" id={@id} data-ts={@ts}>
          <.note_entry :for={{nv, i} <- Enum.with_index(elem(@hs, 0))} id={"#{@id}-h#{i}"} ts={@ts} nv={nv} me={@me} />
          <div :if={elem(@hs, 1) != ""} class="entry user"><div class="bubble"><div class="who tiny">{who(@body)}<time :if={@ts} class="muted" datetime={@ts}> · {short_ts(@ts)}</time></div>{Md.html(elem(@hs, 1))}</div></div>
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

  attr :e, :any, default: nil
  attr :id, :any, default: nil
  attr :text, :any, default: nil

  defp pend_bubble(assigns) do
    ~H"""
    <div class={["entry user pend", "pend-#{g(@e, :state)}"]} id={@id} data-idem={g(@e, :idem)}><div class="bubble"><div class="who tiny">Lili<time class="muted pend-state"> · {Polianka.Bubble.label(g(@e, :state) || :sending, g(@e, :mode))}</time></div>{Md.html(@text)}<span :if={Polianka.Bubble.resend?(g(@e, :state))} class="pend-acts"><button type="button" class="btn small" phx-click="resend" phx-value-idem={g(@e, :idem)}>Resend</button><button type="button" class="btn ghost small" phx-click="discard_pending" phx-value-idem={g(@e, :idem)}>Discard</button></span></div></div>
    """
  end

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
    text = to_string(g(body, :text) || g(e, :text) || "")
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

  @tres_lines 24

  @doc """
  A tool output: the first #{@tres_lines} lines show, "Show all (N lines)" lifts the cap (TS livemd tresfoot); the
  choice (and the Raw choice of a markdown arg) survives a re-render (H27, `Hooks.Fold` + the toggles in modal.js).
  """
  attr :out, :string, required: true

  def tres(assigns) do
    assigns = assign(assigns, n: assigns.out |> String.split("\n") |> length())

    ~H"""
    <pre class="tres">{cap(@out)}</pre><div :if={@n > 24} class="tcfoot tresfoot"><button type="button" class="tcbtn" data-tres-all data-lines={@n}>Show all ({@n} lines)</button></div>
    """
  end

  defp cap(t) when byte_size(t) > 400_000,
    do: String.slice(t, 0, 200_000) <> "\n… (#{String.length(t) - 200_000} more chars)"

  defp cap(t), do: t

  attr :id, :string, required: true
  attr :ts, :any
  attr :tool, :map
  attr :text, :string
  attr :res, :any
  attr :pop, :any, default: nil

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
    <details class={"entry tool #{@cls}#{if g(@tool, :unconfirmed), do: " unconfirmed"}"} id={@id} data-ts={@ts} data-call={g(@tool, :call_id)} data-fold phx-hook="Fold" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
      <summary><span class="ticon" aria-hidden="true">{case @cls do
            "err" -> "✕"
            "ok" -> "✓"
            _ -> "›"
          end}</span><span :if={!@pop} class="tname">{@name}</span><span :if={!@pop} class="targs">{@key}</span><span :if={@pop} class="tpop" data-pop={@pop} title="Open the card"><span class="tname">{@name}</span><span class="targs">{@key}</span><span class="tpop-ic" aria-hidden="true">↗</span></span><span :if={@outc} class={"tout#{if String.starts_with?(@outc, "✕"), do: " terr"}"} title={@outc}>→ {@outc}</span><span :if={!@res} class="tlive" id={"#{@id}-live"} phx-hook="ToolElapsed" data-since={@ts} phx-update="ignore"></span><span class="sr-only">{if @res, do: "done", else: "running"}</span><span :if={g(@tool, :unconfirmed)} class="tunconf muted" title="not yet confirmed as stored">unconfirmed</span></summary>
      <.argv_view :if={@argv} argv={@argv} />
      <.imgs list={@rimgs} />
      <.tres :if={@out && @out != ""} out={@out} />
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
    <.tool_row :if={!g(@e, :_job)} id={@id} ts={@ts} tool={@tool} text={@text} res={@res} pop={tool_pop(@nid, @e, @tool)} />
    <div :if={j = g(@e, :_job)} id={@id} style="display:contents"><.tool_row id={"#{@id}-t"} ts={@ts} tool={@tool} text={@text} res={@res} pop={tool_pop(@nid, @e, @tool)} /><div class="entry xcard status mnr st-working"><PoliankaWeb.Sidebar.icon name="job" class="icon xc-ic j-working" /><span>Job <a href={"/watches/#{j.id}"}>{j.name}</a> started</span><time class="tiny muted">{job_ago(j.at)}</time></div></div>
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
      map_size(Map.drop(a, ["intent"])) > 0 -> {:json, pretty_args(a)}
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
        s -> [{nil, s}]
      end

    sums = own ++ for(r <- ranges, is_binary(r["summary"]), do: {"#{r["start"]} → #{r["end"]}", r["summary"]})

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

  attr :a, :map, required: true

  attr :tid, :any,
    default: nil,
    doc: "topic of the ask: answers go with it (topic manager page shows other sessions' asks)"

  attr :from, :any, default: nil, doc: "asking session's name, shown on the topic manager's page"

  attr :dom, :string,
    default: "ask",
    doc: "dom id prefix (inline chat copies use \"cask\" so they don't clash with the rail)"

  def ask_card(assigns) do
    assigns = ask_assigns(assigns)

    ~H"""
    <div class={"card ask pcx ask-#{@kind} #{if @status != "open", do: @status}"} id={"#{@dom}-#{@id}"} data-pc={"ask:#{@id}"} data-node={@node}
      data-pop={@pop} tabindex={@pop && "0"} title={@pop && "Open the full card"}>
      <div class="meta pc-head">
        <span class="ask-kicker">{@kicker}</span>
        <span :if={@from} class="ask-from tiny muted">· {@from}</span>
        <span class="pc-take">{@take}</span>
      </div>
      <div class="pc-body">
        <div class="take ask-take">{@take}</div>
        <p :if={@q && @q != @take} class="ask-q">{@q}</p>
        <.ask_qset :if={@status == "open" and @qset != []} dom={@dom} id={@id} node={@node} atid={@atid} qset={@qset} partial={@partial} />
        <div :if={@status == "open" and @qset == []} class="opts row">
          <button :for={o <- @opts} type="button" class="btn" phx-click="answer" phx-value-ask={@id}
            phx-value-answer={opt_id(o)} phx-value-node={@node} phx-value-topic={@atid} title={g(o, :consequence)}>{opt_label(o)}</button>
          <.live_component :if={@edit} module={PoliankaWeb.Controls.AccessEditor} id={"#{@dom}-acc-#{@id}"} ask={@a} />
        </div>
        <div :if={@status == "open" and @gopts != []} class="ask-always" data-ask-always>
          <span class="aa-k">Always allow</span>
          <span class="aa-btns"><button :for={o <- @gopts} type="button" class="btn sm ghost" phx-click="answer" phx-value-ask={@id}
            phx-value-answer={opt_id(o)} phx-value-node={@node} phx-value-topic={@atid} title={g(o, :consequence)}>{opt_label(o)}</button></span>
          <span :if={@allows} class="aa-allows small muted" title="what this allows">{@allows}</span>
        </div>
        <div :if={@status == "open" and @grant_ref} class="small muted">grant {@grant_ref} did not cover this.</div>
        <.ask_free :if={@status == "open" and @qset == []} id={@id} node={@node} atid={@atid} />
      </div>
    </div>
    """
  end

  attr :dom, :string, required: true
  attr :id, :string, required: true
  attr :node, :any, default: nil
  attr :atid, :any, default: nil
  attr :qset, :list, required: true
  attr :partial, :boolean, default: false

  defp ask_qset(assigns) do
    ~H"""
    <form phx-submit="answer" class="ask-qset" id={"#{@dom}-qs-#{@id}"}>
      <input type="hidden" name="ask" value={@id} />
      <input :if={@node} type="hidden" name="node" value={@node} />
      <input :if={@atid} type="hidden" name="topic" value={@atid} />
      <fieldset :for={{qq, i} <- Enum.with_index(@qset)} class="ask-qs-q">
        <legend class="ask-q">{g(qq, :question) || g(qq, :q) || g(qq, :id)}<span :if={@partial and g(qq, :skip) not in [false, 0]} class="tiny muted"> (optional)</span></legend>
        <label :for={o <- qopts(qq)} class="ask-qs-opt" title={g(o, :consequence)}>
          <input :if={g(qq, :multi) in [true, 1]} type="checkbox" name={"answers[#{g(qq, :id) || i}][options][]"} value={opt_id(o)} />
          <input :if={g(qq, :multi) not in [true, 1]} type="radio" name={"answers[#{g(qq, :id) || i}][option]"} value={opt_id(o)} />
          {opt_label(o)}
        </label>
        <input :if={g(qq, :allow_free_text) not in [false, 0]} type="text" name={"answers[#{g(qq, :id) || i}][text]"} placeholder={if qopts(qq) == [], do: "Your answer…", else: "Or in your own words…"} autocomplete="off" />
      </fieldset>
      <button class="btn primary">Answer</button>
    </form>
    """
  end

  attr :id, :string, required: true
  attr :node, :any, default: nil
  attr :atid, :any, default: nil

  defp ask_free(assigns) do
    ~H"""
    <form phx-submit="answer" class="ask-free row">
      <input type="hidden" name="ask" value={@id} />
      <input :if={@node} type="hidden" name="node" value={@node} />
      <input :if={@atid} type="hidden" name="topic" value={@atid} />
      <input type="text" name="answer" placeholder="Answer in your own words…" autocomplete="off" />
      <button class="btn primary">Answer</button>
    </form>
    """
  end

  defp ask_assigns(assigns) do
    a = assigns.a
    qs = g(a, :questions) || []

    qs =
      if is_binary(qs),
        do:
          (case JSON.decode(qs) do
             {:ok, l} when is_list(l) -> l
             _ -> []
           end),
        else: qs

    # a question set of several questions answers through one form (answers[qid][option|options[]|text])
    qset = if length(qs) > 1, do: qs, else: []
    q = g(a, :question) || qs |> List.first() |> then(&(g(&1, :question) || g(&1, :q)))
    opts = g(a, :options) || qs |> List.first() |> then(&(g(&1, :options) || []))

    opts =
      if is_binary(opts),
        do:
          (case JSON.decode(opts) do
             {:ok, l} when is_list(l) -> l
             _ -> []
           end),
        else: opts

    # access asks: "edit" opens PoliankaWeb.Controls.AccessEditor (answer_ask option=edit + access)
    access? = to_string(g(a, :irreversible_class)) == "access"
    edit? = access? and Enum.any?(opts, &(opt_id(&1) == "edit"))
    opts = if access?, do: Enum.reject(opts, &(opt_id(&1) == "edit")), else: opts
    # TS _ask_card.html permissions revamp: standing grants (grant_*) go on one compact "Always allow" row
    # under the main (allow once) buttons; access cards keep theirs inline
    {gopts, opts} =
      if access?, do: {[], opts}, else: Enum.split_with(opts, &String.starts_with?(to_string(opt_id(&1)), "grant_"))

    status = to_string(g(a, :status) || "open")
    kind = PoliankaWeb.Read.Timeline.kind(a)
    node = g(a, :node) || g(a, :session)
    tid = assigns.tid || g(a, :topic)

    assign(assigns,
      id: to_string(g(a, :id)),
      take: g(a, :takeaway),
      q: q,
      qset: qset,
      partial: g(a, :allow_partial) in [true, 1],
      opts: opts,
      gopts: gopts,
      allows: g(g(a, :gate) || %{}, :allows),
      grant_ref: g(a, :grant_ref),
      status: status,
      kind: kind,
      kicker: PoliankaWeb.Read.Timeline.kicker(kind, status == "open"),
      node: node && to_string(node),
      atid: tid && to_string(tid),
      edit: edit?,
      # Start / access-request card: click opens the full popup (PoliankaWeb.StartCardController)
      pop: pop_url(a, access?, node, tid)
    )
  end

  defp qopts(q) do
    case g(q, :options) do
      l when is_list(l) ->
        l

      b when is_binary(b) ->
        case JSON.decode(b) do
          {:ok, l} when is_list(l) -> l
          _ -> []
        end

      _ ->
        []
    end
  end

  # Start / access-request and build-spec cards: a click opens the full card popup (start_card.js [data-pop])
  defp pop_url(a, access?, node, tid) do
    q = "?" <> URI.encode_query(if(node, do: [node: node], else: [topic: tid]))

    cond do
      access? -> "/frag/start/#{g(a, :id)}" <> q
      PoliankaWeb.Components.SpecCard.spec?(stringify(a)) -> "/frag/spec/#{g(a, :id)}" <> q
      true -> nil
    end
  end

  defp stringify(a) when is_map(a), do: Map.new(a, fn {k, v} -> {to_string(k), v} end)

  attr :a, :map, required: true
  attr :from, :any, default: nil
  attr :dom, :string, default: "askd"

  @doc "A decided ask (answered / allowed / denied / started / cancelled) as one muted line."
  def ask_outcome(assigns) do
    {kicker, take, verdict} = PoliankaWeb.Read.Timeline.outcome(assigns.a)

    assigns =
      assign(assigns,
        id: to_string(g(assigns.a, :id)),
        kicker: kicker,
        take: take,
        verdict: verdict,
        st: PoliankaWeb.Read.Timeline.status(assigns.a),
        at: PoliankaWeb.Read.Timeline.decided_time(assigns.a),
        lines: PoliankaWeb.Read.Timeline.answer_lines(assigns.a),
        # a decided build spec still opens its full spec on click
        pop:
          PoliankaWeb.Components.SpecCard.spec?(stringify(assigns.a)) &&
            pop_url(assigns.a, false, g(assigns.a, :node) || g(assigns.a, :session), g(assigns.a, :topic))
      )

    ~H"""
    <div class={"mnr cline xrow ask-done ask-#{@st} muted"} id={"#{@dom}-#{@id}"} data-pc={"ask:#{@id}"}
      data-pop={@pop} tabindex={@pop && "0"} title={@pop && "Open the full spec"}
      phx-click={!@pop && Phoenix.LiveView.JS.toggle_class("x-open")}>
      <span class="mnr-s">{@kicker}<span :if={@from}> · {@from}</span> · {@take} → <b>{@verdict}</b><span :if={@at} class="ask-at"> · {@at}</span></span>
      <ul :if={length(@lines) > 1} class="ask-lines"><li :for={{q, txt} <- @lines}><span class="q">{q}</span> → {txt}</li></ul>
      <button :if={PoliankaWeb.Controls.SessionCards.withdrawable?(@a)} type="button" class="btn ghost tiny ask-wd"
        phx-click="withdraw" phx-value-ask={@id} phx-value-topic={g(@a, :topic)} phx-target="#sx"
        data-confirm="Withdraw your answer? The agent will be asked again.">Withdraw my answer</button>
    </div>
    """
  end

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
          <% {verb, what, via} = PoliankaWeb.Read.Timeline.grant_line(@row) %>
          <div class={"mnr cline xrow grant-#{verb} muted"} phx-click={Phoenix.LiveView.JS.toggle_class("x-open")}><span class="mnr-ic" aria-hidden="true">🔑</span><span class="mnr-s">{@from || "session"} · {verb} <code>{what}</code><span :if={via}> · via {via}</span></span><button :if={verb == "granted" and g(@row, :policy_id) && !g(@row, :revoked_at)} type="button" class="btn ghost tiny grant-rv" phx-click="revoke" phx-value-policy={g(@row, :policy_id)} phx-value-topic={g(@row, :topic)} phx-target="#sx" data-confirm="Revoke this standing grant?">Revoke</button></div>
        <% :report -> %>
          <PoliankaWeb.ReportLive.Components.chat_item it={PoliankaWeb.ReportCard.item(@row)} />
        <% :item -> %>
          <%= if folds?(@row) do %>
            <.fold id={"#{@id}-f"} k={"card #{PoliankaWeb.ReportLive.Components.lc(@row)}#{if @row.key, do: " key"}"} icon={if @row.key, do: "★", else: "◆"} badge={PoliankaWeb.ReportLive.Components.lvl(@row)} title={@row.takeaway} who={@from} open={true}>
              <PoliankaWeb.ReportLive.Components.chat_item it={Map.put(@row, :full, true)} from={@from} />
            </.fold>
          <% else %>
            <PoliankaWeb.ReportLive.Components.chat_item it={@row} from={@from} />
          <% end %>
        <% :update -> %>
          <div class={["mnr cline update", @row.upd.bad && "upd-bad", !@row.upd.bad && "muted"]}><span class="mnr-ic" aria-hidden="true">⟳</span><span class="mnr-s">{@row.upd.text}<span :if={@row.upd.n > 1}> ×{@row.upd.n}</span></span></div>
        <% :note -> %>
          <div class="mnr cline note muted" title={@row[:text]}><span class="mnr-ic" aria-hidden="true">✎</span><span class="mnr-s"><span :if={@from} class="fd-who">{@from}</span> {@row.takeaway}</span></div>
        <% :done -> %>
          <div class="mnr cline xrow done muted" phx-click={Phoenix.LiveView.JS.toggle_class("x-open")}><span class="mnr-ic" aria-hidden="true">✔</span><span class="mnr-s"><a href={"/n/#{g(@row, :id)}"}>{@from}</a> completed<span :if={o = g(@row, :outcome)}> · {if is_binary(o), do: o, else: g(o, :summary) || g(o, :text) || "done"}</span></span></div>
        <% _ -> %>
      <% end %>
    </div>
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

  defp opt_id(o) when is_binary(o), do: o
  defp opt_id(o), do: to_string(g(o, :id) || g(o, :label) || g(o, :text) || g(o, :value))

  defp opt_label(o) when is_binary(o), do: o
  defp opt_label(o), do: to_string(g(o, :label) || g(o, :text) || g(o, :value) || g(o, :id) || "option")

  attr :s, :map, required: true

  @doc "The composer's buttons: Send; while the agent works Steer (Enter), After turn (Alt+Enter) and Stop (Esc)."
  def composer_mode(assigns) do
    assigns = assign(assigns, working: working?(assigns.s))

    ~H"""
    <div class="row cmode" id={"cmode-#{g(@s, :id)}"}>
      <%= if @working do %>
        <button type="button" class="btn danger cstop" data-stop phx-click="abort" title="Stop the current turn now (Esc)" aria-label="Stop">■</button>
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
  Above the composer box: a status line only while the agent works ("Working · 3 min"; the minutes tick in `Hooks.Elapsed`) and the queued
  After-turn messages as one chip whose Edit takes them back into the box.
  """
  def composer_status(assigns) do
    q = assigns.queued
    assigns = assign(assigns, working: working?(assigns.s), q: List.first(q), qn: length(q), id: g(assigns.s, :id))

    ~H"""
    <div :if={@working} class="cstat" id={"cstat-#{@id}"} phx-hook="Elapsed" data-key={"turn:#{@id}"} role="status">
      <span class="cs-dot" aria-hidden="true"></span><b>Working</b><span class="cs-el" data-elapsed></span>
    </div>
    <div :if={@q} class="cqueue" id={"cqueue-#{@id}"}>
      <span class="cq-k">After turn</span><span class="cq-t" title={@q.text}>{@q.text}</span><span :if={@qn > 1} class="cq-n">+{@qn - 1}</span>
      <button type="button" class="btn ghost tiny" phx-click="edit_queued" title="Take the queued message back into the box to edit it">Edit</button>
    </div>
    """
  end

  defp working?(s), do: (live_status(g(s, :id)) || to_string(g(s, :status))) in ["working", "claimed"]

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
  @doc false
  def live_status(id) when is_binary(id) do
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

  def live_status(_), do: nil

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
        <div class="tc-h"><span class="tc-k">Task</span><b class="tc-ti">{@title}</b><span class="tc-meta">{@meta}</span></div>
        <div :if={@goal} class="tc-goal">{@goal}</div>
        <ul :if={@dw_short != []} class="tc-dw"><li :for={d <- @dw_short}>☐ {d}</li><li :if={@dw_more > 0} class="tc-more">+{@dw_more} more</li></ul>
        <div :if={@acc} class="tc-acc">{@acc}</div>
        <span class="tc-tap">Full task ▾</span>
      </summary>
      <div class="tc-body">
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
end
