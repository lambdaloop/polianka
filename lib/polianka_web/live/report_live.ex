defmodule PoliankaWeb.ReportLive do
  @moduledoc "/n/:nid/report : the session's living report (port of the TS hub's report.html + _report_body.html)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side]}
  import PoliankaWeb.Components.Data, only: [g: 2]
  import PoliankaWeb.ReportLive.Components
  alias Phoenix.LiveView.JS
  alias PoliankaWeb.ClaimLookup
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.ReportLive.{Model, Seen}
  alias PoliankaWeb.SessionLive.Md

  @impl true
  def mount(params, session, socket) do
    nid = Pages.param(params, session, "nid")
    by = to_string((is_map(session) && (session["user"] || session["viewer"])) || "human")

    socket =
      socket
      |> assign(by: by, seen: Seen.get(nid, by), hist: nil, needs_error: nil)
      |> assign(
        nid: nid,
        load_error: nil,
        depth: 1,
        view: "cards",
        filter: "all",
        cap: "8",
        drawer: nil,
        ev: MapSet.new(),
        exp: MapSet.new(),
        rows: MapSet.new(),
        figs_all: false,
        tab: if(is_map(params) and params["tab"] in ~w(research dev), do: params["tab"], else: "research"),
        pop: nil,
        completing: nil,
        diff: nil,
        send_error: nil
      )
      # a cached copy (stale-while-revalidate) paints at once; the connected page swaps in a fresh read
      |> put_report(
        PoliankaWeb.SessionLive.memo({:report, nid}, fn -> Pages.read(:report, [nid]) end,
          scope: &PoliankaWeb.PageWarmer.report_topic/1
        ),
        nil
      )
      |> then(fn s -> if connected?(s), do: start_async(s, :fresh, fn -> Pages.read(:report, [nid]) end), else: s end)

    socket = subscribe_topic(socket)
    # the seen beacon (TS report.html: after 3 s visible): what this viewer saw now counts as seen on the
    # next visit; this page keeps highlighting against the state it opened with
    if connected?(socket), do: Process.send_after(self(), :seen, Polianka.Config.get(:report_seen_ms))
    {:ok, socket}
  end

  defp derive(socket) do
    raw = socket.assigns.report
    nid = socket.assigns.nid
    m = Model.build(raw, nid, socket.assigns.seen)
    s = g(raw, :node) || %{}
    name = s["name"] || nid

    assign(socket,
      m: m,
      s: s,
      name: name,
      tid: g(raw, :topic),
      tname: g(raw, :topic_name) || g(raw, :topic),
      chat: raw |> Model.chat() |> Enum.take(-6),
      nav: Model.nav(raw, nid),
      page_title: "#{(m && m.title) || name} · report · polianka"
    )
  end

  # topic events feed the report refresh: subscribe once, as soon as a read (cached or fresh) names the topic
  defp subscribe_topic(socket) do
    tid = g(socket.assigns.report, :topic)

    if connected?(socket) and is_binary(tid) and socket.assigns[:sub_tid] != tid do
      Pages.subscribe("topic:" <> tid)
      assign(socket, :sub_tid, tid)
    else
      socket
    end
  end

  defp put_report(socket, res, default) do
    case res do
      {:ok, v} -> socket |> assign(:report, slim(v)) |> derive() |> subscribe_topic()
      {:error, why} -> socket |> assign(report: default, load_error: Pages.format_err(why)) |> derive()
    end
  end

  # the topic-wide results/posts only feed the cross-session links: keep the links, drop the rows
  defp slim(raw) when is_map(raw) do
    if Map.has_key?(raw, :topic_results) or Map.has_key?(raw, :topic_posts),
      do: raw |> Map.put(:links, Model.links(raw)) |> Map.drop([:topic_results, :topic_posts]),
      else: raw
  end

  defp slim(raw), do: raw

  @report_tables ~w(reports report_blocks report_revisions report_snapshots report_seen results posts asks attachments
    ledger_entries sessions subagents watches build_gates studio_versions)
  defp report_scope(nid), do: Map.new(~w(reports report_blocks report_revisions report_snapshots), &{&1, nid})

  @impl true
  # topic events are coalesced into one refresh, read off-process (start_async supersedes an in-flight
  # read; on error the last good report stays), so clicks never wait behind a read
  def handle_info({:events, evs}, socket) do
    if live?(socket) || not Enum.any?(List.wrap(evs), &report_event?/1),
      do: {:noreply, socket},
      else: schedule_refresh(socket)
  end

  # table-driven refresh (Folded.live?): any folded table can feed the report, presence-only events change none
  def handle_info({:folded, _seq, tables, keys}, socket) do
    if live?(socket) and
         PoliankaWeb.Folded.touches_keys?(tables, keys, @report_tables, report_scope(socket.assigns.nid)),
       do: schedule_refresh(socket),
       else: {:noreply, socket}
  end

  def handle_info(:refresh, socket) do
    nid = socket.assigns.nid
    {:noreply, socket |> assign(:refresh_pending, false) |> start_async(:fresh, fn -> Pages.read(:report, [nid]) end)}
  end

  # opening the report clears the sidebar mark (the old hub's report_seen beacon); the report page itself
  # shows no "new since" highlighting (removed in 97e8e9e)
  def handle_info(:seen, socket) do
    PoliankaWeb.Unread.mark(socket.assigns.nid)
    {:noreply, socket}
  end

  def handle_info({:control_done, :complete, _nid}, socket) do
    nid = socket.assigns.nid
    {:noreply, socket |> assign(completing: nil) |> start_async(:fresh, fn -> Pages.read(:report, [nid]) end)}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:fresh, {:ok, {:error, _}}, socket) when is_map(socket.assigns.report), do: {:noreply, socket}
  def handle_async(:fresh, {:ok, res}, socket), do: {:noreply, put_report(socket, res, socket.assigns.report)}
  def handle_async(:fresh, _, socket), do: {:noreply, socket}

  @ui ~w(more view tab filter cap allcards drawer ev exp figsall rows popclose popnav popkey pop)
  @act ~w(diff undiff hist answer review send complete pick_version)

  @impl true
  def handle_event(e, p, s) when e in @ui, do: {:noreply, ui(e, p, s)}
  def handle_event(e, p, s) when e in @act, do: {:noreply, act(e, p, s)}
  def handle_event(_, _, s), do: {:noreply, s}

  defp ui("more", _, s), do: assign(s, depth: if(s.assigns.depth == 1, do: 2, else: 1), drawer: nil)
  defp ui("view", %{"v" => v}, s), do: assign(s, view: v)
  defp ui("tab", %{"t" => t}, s) when t in ~w(research dev), do: assign(s, tab: t)
  defp ui("filter", %{"f" => f}, s), do: assign(s, filter: f)
  defp ui("cap", %{"c" => c}, s), do: assign(s, cap: c, view: "cards")
  defp ui("allcards", _, s), do: assign(s, cap: "all", view: "cards")
  defp ui("drawer", %{"id" => id}, s), do: assign(s, drawer: if(s.assigns.drawer == id, do: nil, else: id))
  defp ui("ev", %{"id" => id}, s), do: assign(s, ev: toggle(s.assigns.ev, id))
  defp ui("exp", %{"id" => id}, s), do: assign(s, exp: toggle(s.assigns.exp, id))
  defp ui("figsall", _, s), do: assign(s, figs_all: !s.assigns.figs_all)
  defp ui("rows", %{"id" => id}, s), do: assign(s, rows: toggle(s.assigns.rows, id))
  defp ui("popclose", _, s), do: assign(s, pop: nil)
  defp ui("popnav", %{"d" => d}, s), do: step(s, if(d in ["-1", -1], do: -1, else: 1))
  defp ui("popkey", %{"key" => k}, s), do: popkey(s, k)
  # the full-card popup viewer (feed.js PlkPop): open on a card, page through the visible set, close
  # a claim the page's lists miss (an older version, a findings line) is read by ClaimLookup
  defp ui("pop", %{"id" => id}, s) do
    cond do
      Enum.any?(pseq(Map.put(s.assigns, :pop, nil)), &(&1.id == id)) -> assign(s, pop: id)
      x = ClaimLookup.item(id, s.assigns.tid) -> assign(s, pop: x.id, pop_extra: [x | List.wrap(s.assigns[:pop_extra])])
      true -> s
    end
  end

  defp ui(_, _, s), do: s

  defp popkey(s, k) do
    cond do
      s.assigns.pop == nil -> s
      k in ["ArrowRight", "j"] -> step(s, 1)
      k in ["ArrowLeft", "k"] -> step(s, -1)
      k == "Escape" -> assign(s, pop: nil)
      true -> s
    end
  end

  defp act("diff", %{"sha" => sha}, s), do: show_diff(s, sha)
  defp act("undiff", _, s), do: assign(s, diff: nil)
  defp act("hist", p, s), do: history_step(s, p)
  defp act("answer", %{"ask" => aid, "answers" => %{} = raw} = p, s), do: answer_many(s, aid, raw, p)
  defp act("answer", %{"ask" => aid, "answer" => ans} = p, s), do: answer_one(s, aid, String.trim(ans), p)
  defp act("review", %{"rid" => rid, "st" => st}, s) when st in ["accepted", "rejected"], do: review(s, rid, st)
  defp act("send", %{"text" => text}, s), do: send_text(s, text)
  defp act("complete", %{"node" => nid}, s) when is_binary(nid), do: assign(s, completing: complete_node(s, nid))

  defp act("pick_version", %{"id" => rid, "v" => v}, s) when is_binary(rid),
    do: pick_version(s, rid, Integer.parse(to_string(v)))

  defp act(_, _, s), do: s

  # Lili picks one version of a claim in its popup: recorded, and the popup shows it at once
  defp pick_version(%{assigns: %{m: %{} = m}} = s, rid, {v, ""}) do
    opts = if s.assigns.tid, do: [topic: s.assigns.tid], else: [node: s.assigns.nid]

    case Pages.action(:pick_version, [rid, v, opts]) do
      {:ok, _} ->
        mark = fn l ->
          Enum.map(l, &if(&1.id == rid and is_map(&1[:cl]), do: put_in(&1, [:cl, :picked], v), else: &1))
        end

        m = m |> Map.update(:cl, [], mark) |> Map.update(:pinned, [], mark) |> Map.update(:feed, [], mark)
        assign(s, m: m, pop_extra: mark.(List.wrap(s.assigns[:pop_extra])))

      {:error, r} ->
        err(s, "Pick not saved (#{fmt_err(r)}).")

      _ ->
        s
    end
  end

  defp pick_version(s, _, _), do: s

  # the diff popup of a Development row: the repo comes from the model, never from the client
  defp show_diff(s, sha) do
    c = Enum.find((s.assigns.m && s.assigns.m.commits) || [], &(is_map(&1) and &1["sha"] == sha))

    d =
      case c && PoliankaWeb.ReportLive.Git.show(c["repo"], sha) do
        {:ok, d} ->
          Map.put(d, :msg, c["msg"])

        _ ->
          %{
            sha: sha,
            msg: c && c["msg"],
            error: "This commit's diff isn't readable here (no repo on this machine, or the commit is gone)."
          }
      end

    assign(s, diff: d)
  end

  defp history_step(s, p) do
    m = s.assigns.m

    r =
      case Integer.parse(to_string(p["rev"] || "")) do
        {i, _} -> i
        _ -> nil
      end

    hist =
      cond do
        m == nil -> nil
        r -> r
        s.assigns.hist -> nil
        true -> m.revisions |> Enum.map(& &1["rev"]) |> Enum.filter(&is_integer/1) |> Enum.max(fn -> nil end)
      end

    assign(s, hist: hist)
  end

  # a several-question card: answers[qid][option | options[] | text]; blank questions are left out
  defp answer_many(socket, aid, raw, p) do
    answers = for {qid, v} <- raw, v = clean_answer(v), into: %{}, do: {qid, v}

    key =
      "ask:" <>
        aid <>
        ":" <> Base.url_encode64(:crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(answers))), padding: false)

    post_answer(socket, aid, %{"answers" => answers}, key, p)
  end

  defp answer_one(socket, _aid, "", _p), do: socket

  defp answer_one(socket, aid, ans, p),
    do:
      post_answer(
        socket,
        aid,
        ans,
        "ask:" <> aid <> ":" <> Base.url_encode64(:crypto.hash(:sha256, ans), padding: false),
        p
      )

  defp post_answer(socket, aid, body, idem_key, p) do
    t = present(p["topic"]) || socket.assigns.tid
    opts = [idem_key: idem_key, node: present(p["node"]) || socket.assigns.nid] ++ if(t, do: [topic: t], else: [])

    case Pages.action(:answer_ask, [aid, body, opts]) do
      {:error, r} -> err(socket, "Answer not sent (#{fmt_err(r)}).")
      _ -> socket |> assign(needs_error: nil, report: answered(socket.assigns.report, aid)) |> derive()
    end
  end

  # claims backed by a result: Accept / Reject (TS _report_body claim actions → /api/results/{rid}/review)
  defp review(socket, rid, st) do
    opts = if socket.assigns.tid, do: [topic: socket.assigns.tid], else: []

    case Pages.action(:review_result, [rid, st, opts]) do
      {:error, r} -> err(socket, "Review not saved (#{inspect(r)}).")
      _ -> socket |> assign(needs_error: nil, report: reviewed(socket.assigns.report, rid, st)) |> derive()
    end
  end

  defp send_text(socket, text) do
    if String.trim(text) == "" do
      assign(socket, send_error: "Nothing to send: type a message.")
    else
      idem_key = "web-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      # anchored to the revision on screen (TS report chat: "[re: report <nid> v<rev>] ...")
      rev = (socket.assigns.m && socket.assigns.m.rev) || 0
      text = "[re: report #{socket.assigns.nid} v#{rev}] " <> String.trim(text)

      case Pages.action(:send, [socket.assigns.nid, text, [mode: :send, idem_key: idem_key]]) do
        {:error, r} -> assign(socket, send_error: "Not sent (#{inspect(r)}).")
        _ -> assign(socket, send_error: nil)
      end
    end
  end

  @doc false
  def pseq(%{m: nil}), do: []
  # a claim popup steps through the claims only (spec 2.1); a post popup through the posts
  def pseq(%{m: m, filter: f} = a) do
    cl = Map.get(m, :cl, [])

    if a[:pop] && Enum.any?(cl, &(&1.id == a[:pop])),
      do: cl,
      else: Enum.uniq_by(cl ++ m.pinned ++ Enum.filter(m.feed, &pass(&1, f)) ++ List.wrap(a[:pop_extra]), & &1.id)
  end

  defp step(s, k) do
    seq = pseq(s.assigns)

    case Enum.find_index(seq, &(&1.id == s.assigns.pop)) do
      nil -> s
      i -> assign(s, pop: Enum.at(seq, max(0, min(i + k, length(seq) - 1))).id)
    end
  end

  defp present(v) when is_binary(v), do: if(String.trim(v) == "", do: nil, else: v)
  defp present(_), do: nil

  defp answered(raw, aid) when is_map(raw) do
    k = if Map.has_key?(raw, :asks), do: :asks, else: "asks"

    Map.update(raw, k, [], fn l ->
      Enum.map(l || [], &if(to_string(&1["id"]) == aid, do: Map.put(&1, "status", "answered"), else: &1))
    end)
  end

  defp answered(raw, _), do: raw

  defp reviewed(raw, rid, st) when is_map(raw) do
    k = if Map.has_key?(raw, :results), do: :results, else: "results"

    Map.update(raw, k, [], fn l ->
      Enum.map(l || [], &if(to_string(&1["id"]) == rid, do: Map.put(&1, "status", st), else: &1))
    end)
  end

  defp reviewed(raw, _, _), do: raw

  # the session row the "Mark complete…" card button names: this page's own node, else a bare row
  defp complete_node(s, nid) do
    own = s.assigns[:s] || %{}
    if own["id"] == nid, do: own, else: %{"id" => nid, "name" => nid}
  end

  defp toggle(set, id), do: if(MapSet.member?(set, id), do: MapSet.delete(set, id), else: MapSet.put(set, id))

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@tid} mainclass="reportmain">
    <:crumbs><a :if={@tid} href={"/t/#{@tid}"}>{@tname}</a><span class="sep">›</span><a href={"/n/#{@nid}"}>{@name}</a><span class="sep">›</span>report</:crumbs>
    <PoliankaWeb.SessionLive.shead s={@s} nid={@nid} tid={@tid} tname={@tname} root={@s["is_root"] in [true, "true", 1]} tabs={rp_tabs(@s, @tid, @tab, @nid)} />
    <div class="rp-wrap" id="rp" data-node={@nid} data-rev={(@m && @m.rev) || 0} data-depth={@depth}>
    <div class="rp-grid solo">
    <article class="rp-doc" aria-label="Report">
    <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
    <.body tab={@tab} tname={@tname} m={@m} hist={@hist} tid={@tid} needs_error={@needs_error} s={@s} name={@name} nid={@nid} view={@view} filter={@filter} cap={@cap} depth={@depth} drawer={@drawer} ev={@ev} exp={@exp} rowsopen={@rows} figs_all={@figs_all} />
    </article>
    </div></div>
    <.popup seq={pseq(assigns)} pop={@pop} rows={@rows} />
    <.diff_dlg diff={@diff} />
    <.live_component :if={@completing} module={PoliankaWeb.Controls.CompleteDialog} id="cmpl" node={@completing} notify={self()} />
    </PoliankaWeb.Layouts.app>
    """
  end

  defp popup(assigns) do
    seq = assigns.seq
    i = Enum.find_index(seq, &(&1.id == assigns.pop))
    assigns = assign(assigns, i: i, it: i && Enum.at(seq, i), n: length(seq))

    ~H"""
    <dialog id="rp-pop" class={["plk-pop", @n <= 1 && "single"]} phx-hook="RpPop" phx-mounted={JS.ignore_attributes(["open"])} data-open={@it && @it.id} aria-label={(@it && @it.takeaway) || "Full card"}>
    <div class="p-wrap"><div :if={@it} class="p-box"><div class="p-bar"><button type="button" class="p-nav p-prev" phx-click="popnav" phx-value-d="-1" disabled={@i == 0} aria-label="Previous card" title="Previous (←)">‹</button><button type="button" class="p-nav p-next" phx-click="popnav" phx-value-d="1" disabled={@i >= @n - 1} aria-label="Next card" title="Next (→)">›</button><span class="p-ct" aria-live="polite">{if @n > 1, do: "#{@i + 1} / #{@n}"}</span><button type="button" class="p-x" phx-click="popclose" aria-label="Close" title="Close (Esc)">✕</button></div>
    <div class="p-body" tabindex="-1"><.popcard it={@it} rows={MapSet.member?(@rows, "pop:" <> @it.id)} /></div></div></div>
    </dialog>
    """
  end

  # same tabs as the Chat page (PoliankaWeb.SessionLive.sess_tabs), as in-page buttons, with counts
  defp rp_tabs(s, tid, tab, nid) do
    on = if tab == "dev", do: :dev, else: :research

    PoliankaWeb.SessionLive.sess_tabs(s["is_root"] in [true, "true", 1], tid, nid, true, on, %{
      research: %{id: "rp-tab-research", href: nil, click: "tab", value: "research"},
      dev: %{id: "rp-tab-dev", href: nil, click: "tab", value: "dev"}
    })
  end

  defp body(%{m: nil} = assigns) do
    ~H"""
    <div id="rp-body"><p class="rp-meta muted">No report yet · it starts with the session’s first turn · <a href={"/n/#{@nid}"}>transcript</a></p></div>
    """
  end

  defp body(assigns) do
    m = assigns.m
    strip = if m.light and m.feed == [] and m.pinned == [], do: m.figures, else: m.extra_figures
    {rows, tail, any} = layout(m.feed, assigns.view, assigns.filter, assigns.cap)
    st = assigns.m.status
    n_cl = length(Map.get(m, :cl, []))
    cms = Enum.filter(m.commits, &is_map/1)

    has_dev = dev_content?(m, cms)
    tabs = n_cl > 0 or has_dev
    tab = if assigns[:tab] == "dev", do: "dev", else: "research"

    assigns =
      assign(assigns,
        strip: strip,
        rows: rows,
        tail: tail,
        any: any,
        st: st,
        live: st not in ["complete", "stopped"],
        n_cl: n_cl,
        n_cm: length(cms),
        has_dev: has_dev,
        tabs: tabs,
        tab: tab
      )

    report_body(assigns)
  end

  defp dev_content?(m, cms) do
    cms != [] or Map.get(m, :checks, []) != [] or Map.get(m, :done_when, []) != [] or (m[:risks] || []) != [] or
      (m[:follow] || []) != [] or m[:change] != nil
  end

  defp report_body(assigns) do
    ~H"""
    <div id="rp-body" data-rp-rev={@m.rev}>
    <p class="rp-meta rp-asked"><span :if={@m[:task]}>Asked{if Model.et(@m.task.at), do: " #{Model.et(@m.task.at)}"}: <span class="rp-task">{@m.task.text}</span> · </span><span :if={Model.et(@m.as_of)}>as of <time datetime={@m.as_of}>{Model.et(@m.as_of)} ET</time> · </span>{if !@m.fallback, do: "v#{@m.rev}"}{if @m.confidence, do: " · confidence #{@m.confidence}"}<%= if @m.n_revs > 1 do %> · <button type="button" class="rp-link" phx-click="hist" aria-expanded={to_string(@hist != nil)}>history</button><% end %></p>
    <.history :if={@hist} h={Model.rev_model(@m.revisions, @hist)} />
    <%= if @tab == "dev" do %>
    <.dev commits={@m.commits} checks={Map.get(@m, :checks, [])} done_when={Map.get(@m, :done_when, [])} access_now={Map.get(@m, :access_now)} change={@m[:change] || (@m.mode == "build" && @m.result) || nil} why={@m[:why]} risks={@m[:risks] || []} follow={@m[:follow] || []} />
    <% end %>
    <%= if @tab == "research" do %>
    <.answer m={@m} />
    <.claims :if={Map.get(@m, :cl, []) != []} cl={@m.cl} />
    <.notes_fold :if={Map.get(@m, :notes_l, []) != []} notes={@m.notes_l} />
    <div :if={@m.notdone != []} class="rp-dl" id="rp-notchecked"><div class="rp-k">Not checked</div><div :for={x <- @m.notdone} class="dl-row"><span class="dl-g rp-amber" aria-hidden="true">○</span>{if is_map(x), do: x["text"] || cell(x), else: x}</div></div>
    <.footblocks :if={Map.get(@m, :footer)} f={@m.footer} part="choices" />
    <.older :if={@m.feed != [] or @m.pinned != [] or @strip != [] or @m.more != []} m={@m} strip={@strip} live={@live} figs_all={@figs_all} view={@view} filter={@filter} cap={@cap} rows={@rows} exp={@exp} tail={@tail} any={@any} depth={@depth} drawer={@drawer} hist={@hist} ev={@ev} />
    <% end %>
    <.footblocks :if={Map.get(@m, :footer)} f={@m.footer} part={if @tab == "research", do: "rest", else: "all"} />
    </div>
    """
  end

  attr :m, :map, required: true

  defp answer(assigns) do
    ~H"""
    <section :if={@m.result} class="rp-b rp-res" aria-label="Answer"><div class="rp-k">Answer</div><p class={["rp-result", @m.stale && "rp-stale"]}>{@m.result}<span :if={@m.stale && Model.et(@m.result_at)} class="rp-asof" title="Older than the newest claim or commit"> · as of {Model.et(@m.result_at)}</span></p></section>
    """
  end

  attr :h, :map, default: nil

  defp history(%{h: nil} = assigns), do: ~H""

  defp history(assigns) do
    ~H"""
    <section class="rp-b rp-hist" id="rp-hist" aria-label="History">
    <div class="rp-k">v{@h.rev}{if @h.rev == @h.latest, do: " · latest"} · <time datetime={@h.at}>{hm(@h.at)}</time>
    <button type="button" class="rp-link" phx-click="hist" phx-value-rev={@h.prev} disabled={!@h.prev}>‹ v{@h.prev}</button>
    <button type="button" class="rp-link" phx-click="hist" phx-value-rev={@h.next} disabled={!@h.next}>v{@h.next} ›</button>
    <button type="button" class="rp-link" phx-click="hist" aria-label="Close history">✕</button></div>
    <p :if={@h.diff_line} class="small">{@h.diff_line}</p><p :if={@h.note} class="small muted">{@h.note}</p>
    <ul class="rp-list rp-hrows"><li :for={r <- @h.rows} class={r.chg && "rp-chg"}><b>{r.kind}</b> · {r.gist}</li><li :for={r <- @h.gone} class="gone"><s><b>{r.kind}</b> · {r.gist}</s></li></ul>
    </section>
    """
  end

  defp sect(drawer, id), do: ["rp-sect", drawer == id && "dr-open"]
  defp cell(v) when is_binary(v) or is_number(v), do: to_string(v)
  defp cell(nil), do: ""
  defp cell(%{"label" => l}), do: to_string(l)
  defp cell(%{"text" => l}), do: to_string(l)
  defp cell(v), do: JSON.encode!(v)
  defp safe_url(u) when is_binary(u), do: if(String.match?(u, ~r{^(https?:|/|#)}i), do: u, else: "#")
  defp safe_url(_), do: "#"

  # presence/autonomy/mode/watch/job events cannot change the report
  @doc false
  defp live?(socket), do: PoliankaWeb.Folded.live?(g(socket.assigns[:report], :topic))

  defp schedule_refresh(socket) do
    if socket.assigns[:refresh_pending] do
      {:noreply, socket}
    else
      Process.send_after(self(), :refresh, Polianka.Config.get(:report_refresh_ms))
      {:noreply, assign(socket, :refresh_pending, true)}
    end
  end

  def report_event?(e) when is_map(e) do
    t = to_string(e[:type] || e["type"] || e[:kind] || e["kind"])
    t == "" or not String.starts_with?(t, ["presence.", "autonomy.", "mode.", "watch.", "job."])
  end

  def report_event?(_), do: true

  # the banner can be off-screen: errors also raise a toast that stays until dismissed
  defp err(socket, msg), do: socket |> assign(needs_error: msg) |> push_event("toast", %{kind: "err", text: msg})

  defp clean_answer(%{} = v) do
    opts = for o <- List.wrap(v["options"]), o not in [nil, ""], do: o

    m =
      %{"option" => v["option"], "options" => if(opts == [], do: nil, else: opts), "text" => v["text"]}
      |> Map.reject(fn {_, x} -> x in [nil, ""] end)

    if m == %{}, do: nil, else: m
  end

  defp clean_answer(_), do: nil

  defp fmt_err({:bad_arg, m}) when is_binary(m), do: m
  defp fmt_err({:broker, e}), do: "broker: " <> fmt_err(e)
  defp fmt_err(r) when is_binary(r), do: r
  defp fmt_err(r), do: inspect(r)

  attr :m, :any, default: nil
  attr :strip, :any, default: nil
  attr :live, :any, default: nil
  attr :figs_all, :any, default: nil
  attr :view, :any, default: nil
  attr :filter, :any, default: nil
  attr :cap, :any, default: nil
  attr :rows, :any, default: nil
  attr :exp, :any, default: nil
  attr :tail, :any, default: nil
  attr :any, :any, default: nil
  attr :depth, :any, default: nil
  attr :drawer, :any, default: nil
  attr :hist, :any, default: nil
  attr :ev, :any, default: nil

  defp older(assigns) do
    ~H"""
    <details class="rp-older" id="rp-older"><summary class="rp-k">Posts and earlier report blocks · {plural(@m.n_feed_posts, "post")}{if @m.n_feed_reports > 0, do: " · #{plural(@m.n_feed_reports, "report")}"} <span class="rp-chev">›</span></summary>
    <p class="rp-fsub">{plural(@m.n_feed_posts, "post")}{if @m.n_feed_reports > 0, do: " · #{plural(@m.n_feed_reports, "report")}"}{if @m.fallback, do: " · hub-listed: #{plural(length(@m.asks), "ask")} · #{plural(length(@m.actions), "action")} · #{plural(length(@m.reported), "report")}"}<%= if @m.now && @live do %> · <span class={Model.any_chg?(@m, ["now"]) && "rp-chg"}>now: {@m.now.doing || "—"}{if @m.now.next, do: " · next: #{@m.now.next}"}</span><% end %></p>
    <section :if={@m.pinned != []} class="rp-keyres f-pins" aria-label="Key results"><div class="f-tl"><.pinrow :for={it <- @m.pinned} it={it} /></div></section>
    <.figures_sec :if={@strip != []} strip={@strip} m={@m} figs_all={@figs_all} />
    <.feed_sec m={@m} view={@view} filter={@filter} cap={@cap} rows={@rows} exp={@exp} tail={@tail} any={@any} />
    <.more_sec m={@m} depth={@depth} drawer={@drawer} hist={@hist} ev={@ev} />
    </details>
    """
  end

  attr :strip, :any, default: nil
  attr :m, :any, default: nil
  attr :figs_all, :any, default: nil

  defp figures_sec(assigns) do
    ~H"""
    <section class={["rp-b rp-figs", Model.any_chg?(@m, ["figure"]) && "rp-chg", @figs_all && "all"]} aria-label="Figures">
    <div class="rp-two"><%= for {f, i} <- Enum.with_index(@strip, 1) do %><figure class={["rp-fig", i > 2 && "rp-extra", !f.blob && "rp-chipfig"]}><%= cond do %><% f.blob -> %><a class="lb" data-lightbox href={"/blob/#{f.blob}/d/view1600"} data-full={"/blob/#{f.blob}"} data-caption={f.caption} target="_blank"><img onerror={miss_js()} loading={if i <= 2, do: "eager", else: "lazy"} decoding="async" src={"/blob/#{f.blob}/d/thumb480"} alt={f.caption} /></a><% f.file -> %><div class="rp-nofig small"><a href={"/blob/#{f.file}"} download>📎 {(f.attachment || f.caption || "file") |> String.split("/") |> List.last()}</a></div><% true -> %><div class="rp-nofig small muted">not uploaded · {(f.attachment || "no file") |> String.split("/") |> List.last()}</div><% end %><figcaption>{f.caption}<span :if={f.made_by} class="rp-madeby"> · {f.made_by}</span></figcaption></figure><% end %></div>
    <button :if={length(@strip) > 2} type="button" class="rp-link small" phx-click="figsall" aria-expanded={to_string(@figs_all)}>{if @figs_all, do: "fewer figures", else: "all #{length(@strip)} figures"}</button></section>
    """
  end

  attr :m, :any, default: nil
  attr :view, :any, default: nil
  attr :filter, :any, default: nil
  attr :cap, :any, default: nil
  attr :rows, :any, default: nil
  attr :exp, :any, default: nil
  attr :tail, :any, default: nil
  attr :any, :any, default: nil

  defp feed_sec(assigns) do
    ~H"""
    <%= if @m.feed != [] or @m.pinned != [] do %>
    <div class="f-bar"><span class="f-seg" role="group" aria-label="View"><button :for={v <- ~w(cards sheet)} type="button" phx-click="view" phx-value-v={v} class={@view == v && "on"}>{String.capitalize(v)}</button></span><span class="f-fl" role="group" aria-label="Filter"><button :for={{f, l} <- [{"all", "All"}, {"ms", "Milestones"}, {"fig", "With figures"}]} type="button" phx-click="filter" phx-value-f={f} class={@filter == f && "on"}>{l}</button></span><span class="f-cap" role="group" aria-label="Cards before the sheet">cards <button :for={c <- ~w(4 8 16 all)} type="button" phx-click="cap" phx-value-c={c} class={@cap == c && "on"}>{c}</button></span></div>
    <section class="rp-feed f-feed" id="rp-s-posts" data-view={@view} data-cap={@cap} data-filter={@filter} aria-label="Posts and results">
    <div class="f-tl"><.card :for={{it, on, _t, fday} <- @rows} :key={it.id} it={it} on={on} fday={fday} exp={MapSet.member?(@exp, it.id)} /></div>
    <div class="f-tail" hidden={@tail == 0}><div class={["f-day on", @view == "sheet" && "sheetonly"]}>Earlier · <span>{@tail}</span> · as a sheet <button type="button" class="rp-link" phx-click="allcards">show all as cards</button></div><div class="f-sheet"><.tile :for={{it, _c, t, _} <- @rows} it={it} on={t} /></div></div>
    <div class="f-empty" hidden={@any > 0 or @m.feed == []}>No items match this filter.</div>
    </section>
    <% end %>
    """
  end

  attr :m, :any, default: nil
  attr :depth, :any, default: nil
  attr :drawer, :any, default: nil
  attr :hist, :any, default: nil
  attr :ev, :any, default: nil

  defp more_sec(assigns) do
    ~H"""
    <%= if @m.more != [] do %>
    <div class="rp-morerow f-proc small"><button type="button" class="rp-link rp-more" phx-click="more" aria-expanded={to_string(@depth >= 2)}>{if @depth >= 2, do: "▾", else: "▸"} more</button><button :for={x <- @m.more} type="button" class={["f-chip", x.amber && "rp-amber", @drawer == x.id && "on"]} phx-click="drawer" phx-value-id={x.id} aria-expanded={to_string(@drawer == x.id)}>{x.label}{if x.n, do: " #{x.n}"}</button><button :if={@m.n_revs > 1} type="button" class={["f-chip", @hist && "on"]} phx-click="hist" aria-expanded={to_string(@hist != nil)}>history {@m.n_revs}</button></div>
    <div class={["rp-morebody", @drawer && "dr-mode"]} id="rp-morebody">
    <%= if @depth >= 2 or @drawer do %>
    <section :if={@m.claims != []} class={sect(@drawer, "findings")} id="rp-s-findings"><div class="rp-k">Findings</div><.claim :for={c <- @m.claims} :key={c.id} c={c} open={MapSet.member?(@ev, c.id) or @depth >= 3} /></section>
    <section :if={@m.tables != []} class={sect(@drawer, "numbers")} id="rp-s-numbers"><div class="rp-k">Numbers</div><div :for={{tb, ti} <- Enum.with_index(@m.tables)} class={["rp-tbl", Model.chg?(@m, tb) && "rp-chg"]}><PoliankaWeb.Ptable.ptable t={PoliankaWeb.Ptable.view(tb)} id={"rp-t#{ti}"} limit={8} /></div></section>
    <section :if={@m.assumptions != []} class={[sect(@drawer, "assumptions"), Model.any_chg?(@m, ["assumptions"]) && "rp-chg"]} id="rp-s-assumptions"><div class="rp-k">Assumptions</div><ul class="rp-list"><li :for={x <- @m.assumptions}>{cell(x)}</li></ul></section>
    <section :if={@m.notes != []} class={sect(@drawer, "notes")} id="rp-s-notes"><div class="rp-k">Notes</div><div :for={n <- @m.notes} class={["rp-note", Model.chg?(@m, n) && "rp-chg"]}><div :if={n["title"] && n["kind"] != "link"} class="small muted">{n["title"]}</div><%= case n["kind"] do %><% "text" -> %><div class="md">{Md.html(n["md"] || n["text"])}</div><% "link" -> %><a href={safe_url(n["href"])} target="_blank" rel="noopener noreferrer nofollow">{n["title"] || n["href"]}</a><% _ -> %><ul class="rp-list"><li :for={x <- List.wrap(n["items"])}>{cell(x)}</li></ul><% end %></div></section>
    <section :if={@m.reports != []} class={sect(@drawer, "reports")} id="rp-s-reports"><div class="rp-k">Reports to manager · {length(@m.reports)}</div><.repline :for={it <- @m.reports} :key={it.id} it={it} /></section>
    <section :if={@m.asks != []} class={sect(@drawer, "asks")} id="rp-s-asks"><div class="rp-k">Asks and answers · {length(@m.asks)}</div><details :for={a <- @m.asks} class="rp-rd rp-ad" open={@depth >= 3}><summary class="rp-rs"><span class="rp-rstar" aria-hidden="true">{case a.status do "answered" -> "✓"; "open" -> "○"; _ -> "×" end}</span> <span class="rp-rclaim">{a.takeaway}</span><span class="rp-rbits"> · {a.status}{if a.answer != "", do: " · #{trunc(a.answer, 70)}"}<span class="rp-ropen"></span></span></summary><div class="rp-rbody"><div :if={a.body} class="md rp-rtext">{Md.html(a.body)}</div><p :if={a.answer != ""}><span class="muted small">answer:</span> {a.answer}</p><div class="small muted"><time datetime={a.created_at}>{hm(a.created_at)}</time></div></div></details></section>
    <section :if={@m.actions != []} class={sect(@drawer, "actions")} id="rp-s-actions"><div class="rp-k">Actions · {length(@m.actions)}</div><ul class="rp-list"><li :for={x <- @m.actions}><b>{x.action}</b> · {x.outcome}<%= for {k, v} <- x.extracted do %> · {k} {cell(v)}<% end %> <span class="muted small">{trunc(x.summary, 120)}</span></li></ul></section>
    <section :if={@m.deploys != []} class={sect(@drawer, "deploys")} id="rp-s-deploys"><div class="rp-k">Deploys · {length(@m.deploys)}</div><ul class="rp-list"><li :for={d <- @m.deploys}><code class="rp-sha">{String.slice(d.ref, 0, 7)}</code> → {d.target} · {d.outcome}{if d.secs, do: " · #{d.secs} s"} <span class="muted small"><time datetime={d.at}>{hm(d.at)}</time></span></li></ul></section>
    <section :if={@m.notdone != []} class={[sect(@drawer, "notdone"), Model.any_chg?(@m, ["notdone"]) && "rp-chg"]} id="rp-s-notdone"><div class="rp-k">Not done · not checked</div><ul class="rp-list"><li :for={x <- @m.notdone}>{if is_map(x), do: x["text"] || cell(x), else: x}</li></ul></section>
    <section :if={@m.decisions != []} class={sect(@drawer, "open")} id="rp-s-open"><div class="rp-k">Decisions</div><div :for={d <- @m.decisions} class={["rp-dec", d[:chg] && "rp-chg"]}><p :if={d.status == "open"}><a href="/inbox" class="ptr-a">→ decision · {d.title}</a> <span class="muted small">· in Needs you</span></p><p :if={d.status != "open"} class="muted">✓ decided · {d.title}</p></div></section>
    <% end %>
    </div>
    <% end %>
    """
  end
end
