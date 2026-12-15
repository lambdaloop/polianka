defmodule PoliankaWeb.SessionLive do
  @moduledoc """
  Session page `/n/:nid` (port of the hub's session.html, ranks 1-2 of docs/phase3.md).

  * transcript: a LiveView stream (never the whole transcript in assigns); "Load earlier messages"
    pages back with `Read.transcript(nid, before: cursor)` and inserts at the top
  * live: `"topic:" <> tid` events refetch the newest page (stream ids dedupe), `"node:" <> nid`
    `{:stream, %{text: ...}}` shows the in-flight partial
  * composer: draft in localStorage (hook `Draft`, key `draft:<nid>`, textarea is phx-update=ignore
    so model switches and reconnects never clobber it); every send carries an idem key made by the
    hook (kept across retries, renewed after a successful send) and shows a pending bubble until the
    user entry arrives
  * ask cards: `Read.open_asks(nid)`, answered with `Actions.answer_ask(id, answer, idem_key: key)`
  * controls (lane L3b): ModelPicker in the composer bar, SessionMenu behind ⋯
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  on_mount PoliankaWeb.JobSheet
  @jobs_tick_ms 30_000
  on_mount PoliankaWeb.CardPop
  import PoliankaWeb.SessionLive.Components
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.SessionLive.Cards

  alias PoliankaWeb.SessionLive.{
    Commands,
    Composer,
    Header,
    Lag,
    Load,
    Model,
    Panels,
    Pending,
    Refresh,
    Streaming,
    Transcript
  }

  import Data, only: [g: 2]

  @impl true
  def mount(%{"nid" => nid}, _session, socket) do
    socket =
      socket
      |> assign(Load.blank(nid))
      |> stream_configure(:entries, dom_id: &entry_dom_id/1)
      |> stream(:entries, [])
      |> stream(:live, [])
      |> attach_hook(:shape_info, :handle_info, &__MODULE__.shape_info/2)
      |> attach_hook(:shape_event, :handle_event, &__MODULE__.shape_event/3)
      |> Lag.watch()

    {:ok, Load.load(socket, nid)}
  end

  # A sidebar click between sessions is a live patch: same process and DOM (sidebar untouched), the
  # page below is swapped for the new session. The first call (right after mount) and ?job= patches
  # keep the same nid and change nothing here.
  @impl true
  def handle_params(%{"nid" => nid}, _uri, socket) do
    if socket.assigns.nid == nid, do: {:noreply, socket}, else: {:noreply, Load.switch(socket, nid)}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # Hot reload can add assigns that a running LV never got from mount (robustness 5): fill any
  # missing default before each callback instead of crashing with KeyError. Remote captures only,
  # so the hooks survive a module reload.
  @doc false
  def shape_info(_msg, socket), do: {:cont, Load.fill_shape(socket)}
  @doc false
  def shape_event(_ev, _params, socket), do: {:cont, Load.fill_shape(socket)}

  @composer ~w(send cmd_resend resend discard_pending restore_pending edit_queued send_now abort)
  @commands ~w(complete answer topic_op unsup_grant)

  @impl true
  def handle_event("load_older", _p, socket), do: {:noreply, Transcript.load_older(socket)}
  def handle_event(ev, p, socket) when ev in @composer, do: {:noreply, Composer.event(ev, p, socket)}
  def handle_event(ev, p, socket) when ev in @commands, do: {:noreply, Commands.event(ev, p, socket)}

  # ⋯ sends open=1; the sheet's Close / Esc send no value (closes). Explicit state, so a client-side close never desyncs it.
  # the job list dialog (opened from the ⧗ chip by jobs.js) is LiveView-rendered here, so job events and the tick refresh it
  def handle_event("jobs_open", _p, socket), do: {:noreply, socket |> assign(:jobs_dlg, %{}) |> Refresh.refresh_jobs()}
  def handle_event("jobs_close", _p, socket), do: {:noreply, assign(socket, :jobs_dlg, nil)}

  def handle_event("menu", p, socket), do: {:noreply, assign(socket, menu_open: p["open"] in ["1", true])}
  def handle_event("dismiss_error", _p, socket), do: {:noreply, assign(socket, send_error: nil)}

  @stream_msgs [:live, :live_wait, :live_tick, :think_sum, :stream, :ext_stream, :tool_settle]
  @refresh_msgs [:folded, :control_done, :late, :root_asks]

  @impl true
  def handle_info({:events, evs}, socket), do: {:noreply, Refresh.on_events(socket, evs)}
  def handle_info(:ev_flush, socket), do: {:noreply, Refresh.ev_flush(socket)}
  def handle_info({:topic_events, _tid, evs}, socket), do: {:noreply, Refresh.on_events(socket, evs)}
  def handle_info(msg, socket) when elem(msg, 0) in @stream_msgs, do: {:noreply, Streaming.info(msg, socket)}
  def handle_info(msg, socket) when elem(msg, 0) in @refresh_msgs, do: {:noreply, Refresh.info(msg, socket)}
  def handle_info({:pend_check, nid, idem}, socket), do: {:noreply, Pending.check(socket, nid, idem)}

  # the header's job count follows job events (sub-agents, bg tasks, watches) and a slow tick for age-based states
  def handle_info(:jobs_refresh, socket),
    do: {:noreply, socket |> assign(:jobs_pending, false) |> Refresh.refresh_jobs()}

  def handle_info(:jobs_tick, socket) do
    Process.send_after(self(), :jobs_tick, @jobs_tick_ms)
    {:noreply, Refresh.refresh_jobs(socket)}
  end

  def handle_info(:mark_seen, socket) do
    PoliankaWeb.Unread.mark(socket.assigns.nid)
    nid = socket.assigns.nid
    # off the LiveView process: a busy topic can hold its call for seconds (handle_async :mark_seen)
    {:noreply,
     start_async(socket, :mark_seen, fn ->
       # Lili opened this session: its topic moves up in her sidebar
       PoliankaWeb.TopicTouch.touch_node(nid)
       {nid, Data.read(:mark_seen, [nid])}
     end)}
  end

  def handle_info(:load_cmds, socket), do: {:noreply, Pending.load_cmds_async(socket)}
  def handle_info({:stop_timeout, nid}, socket), do: {:noreply, Composer.stop_timeout(nid, socket)}
  # a committed assistant row that came in by the page cursor ends the live draft under it (no double message)
  def handle_info({:page_cursor, _} = m, socket),
    do: {:noreply, Transcript.page_cursor(m, socket) |> Streaming.live_landed()}

  def handle_info({:page_tick, _, _} = m, socket),
    do: {:noreply, Transcript.page_cursor(m, socket) |> Streaming.live_landed()}

  def handle_info(:resync, socket), do: {:noreply, if(socket.assigns.node, do: Refresh.resync(socket), else: socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def render(%{node: nil} = assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app mainclass="sessmain" side={@side} cur_topic={@cur_topic}>
      <div class="empty" style="margin:var(--s4) 0">
        <div class="em-title">{if @error == :not_found, do: "No such session", else: "Couldn't load this session"}</div>
        <p class="muted">{inspect(@error)} · <a href={"/n/#{@nid}"}>try again</a></p>
      </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  def render(assigns), do: assigns |> Panels.view_assigns() |> page()

  defp page(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app mainclass={"sessmain#{if @root, do: " topicmain"}"} side={@side} cur_topic={@cur_topic}>
      <:crumbs><a href={"/t/#{@tid}"}>{@tname}</a><span class="sep">›</span>{g(@s, :name)}</:crumbs>
      <Header.shead s={@s} nid={@nid} tid={@tid} tname={@tname} root={@root} online={assigns[:topic_online] != false} jobs={assigns[:jobs] || 0} jb={assigns[:jb]} has_report={assigns[:has_report] || false} jobs_dlg={assigns[:jobs_dlg]} dec={@asks} names={Model.dec_names(@cards)} parent_name={Header.parent_name(@side, @s)} />
      <Panels.smenu :if={@sm && @menu_open} sm={@sm} s={@s} tid={@tid} tname={@tname} actions={@actions} />
      <div class={"session-grid#{if @root, do: " qgrid"}"} id={"sg-#{@nid}"} data-pane="chat">
        <div class={"tx#{if @root, do: " qchat"}"} data-transcript-node={@nid} data-root={@root && "1"}>
          <Panels.hdr_ops :if={@root} tid={@tid} />
          <.task_card :if={assigns[:task]} t={@task} nid={@nid} node={@node} />
          <Panels.older :if={@more} />
          <p :if={Lag.hint(assigns[:lag])} class="muted lag-hint" role="status">{Lag.hint(assigns[:lag])}</p>
          <div id={"transcript-#{@nid}"} aria-live="polite" phx-update="stream" phx-hook="TxStick" style={assigns[:dead] && "visibility:hidden"}>
            <.entry :for={{id, e} <- @streams.entries} id={id} e={e} q={@root} me={g(@node, :name)} nid={@nid} />
          </div>
          <div id={"pending-#{@nid}"} class="pending" role="status" aria-live="polite">
            <.pend_entry :for={p <- Pending.visible(@pending, @row_cmds)} p={p} />
          </div>
          <div id={"endday-#{@nid}"} class="entry day endday" phx-update="ignore" aria-hidden="true"></div>
          <Panels.tail s={@s} nid={@nid} dead={assigns[:dead]} empty={@empty and not @more} />
          <Panels.partial nid={@nid} live={assigns[:live]} stalled={assigns[:live_stalled] || false} rows={assigns[:streams][:live] || []} />
          <Panels.cmdq nid={@nid} cmds={Model.open_cmds(@cmds)} />
          <Panels.asks :if={!@root and @asks != []} nid={@nid} asks={@asks} />
          <.live_component module={PoliankaWeb.Controls.SessionCards} id="sx" nid={@nid} tid={@tid} root={@root} rev={length(@asks)} />
          <Panels.composer s={@s} nid={@nid} root={@root} mp={@mp} read={@read} actions={@actions} pending={@pending} send_error={@send_error} stopping={@stop_nid == @nid} />
          {Model.pin_script(@nid)}
        </div>
      </div>
      <PoliankaWeb.JobSheet.sheet nid={@nid} job={@job_sheet} />
      <PoliankaWeb.CardPop.popup cards={@cards} pop={@card_pop} extra={@card_extra} here={@card_here} />
    </PoliankaWeb.Layouts.app>
    """
  end

  @impl true
  # the result carries the nid it was read for: a patch to another session between start and finish must drop it
  def handle_async(:post_cards, {:ok, {nid, cards}}, socket) when is_list(cards) do
    if nid == socket.assigns.nid, do: {:noreply, Cards.merge(socket, cards)}, else: {:noreply, socket}
  end

  def handle_async(:post_cards, _, socket), do: {:noreply, socket}

  def handle_async({:stop, nid}, result, socket) do
    if nid == socket.assigns.nid, do: {:noreply, Composer.stop_done(result, socket)}, else: {:noreply, socket}
  end

  # off-process reads carry their nid: a result for a session no longer on the page is dropped
  def handle_async(:mark_seen, {:ok, {nid, {:ok, %{"prev" => prev, "seen" => now}}}}, socket) do
    if nid == socket.assigns.nid,
      do: {:noreply, assign(socket, seen_prev: prev, seen_now: now)},
      else: {:noreply, socket}
  end

  def handle_async(:mark_seen, _, socket), do: {:noreply, socket}

  def handle_async(:cmds, {:ok, {nid, {:ok, cs}}}, socket) when is_list(cs) do
    if nid == socket.assigns.nid,
      do: {:noreply, socket |> assign(cmds: cs) |> Pending.sync_pending()},
      else: {:noreply, socket}
  end

  def handle_async(:cmds, _, socket), do: {:noreply, socket}

  # the cards build of a page: a result for a session no longer on the page is dropped
  def handle_async({:cards, nid}, res, socket) do
    if nid == socket.assigns.nid, do: {:noreply, Transcript.cards_done(socket, res)}, else: {:noreply, socket}
  end

  # public entry points used outside this module (tests, warmer, report/topic pages); the logic lives in the sections
  defdelegate window_cards(cards, page), to: Model
  defdelegate cache_track(us, entries), to: Model
  defdelegate cache_stat(us), to: Model
  defdelegate card_lo(entries, cursor), to: Cards
  defdelegate queued(pending), to: Model
  defdelegate pend_landed?(p, text, ms), to: Model
  defdelegate refresh_flags(evs), to: Model
  defdelegate job_event?(e), to: Model
  defdelegate gather(jobs, ms), to: Load
  defdelegate memo(key, f, opts \\ []), to: Load
  defdelegate warm(nid), to: Load
  defdelegate sess_tabs(root, tid, nid, show, on, extra \\ %{}), to: Header
  defdelegate shead(assigns), to: Header
  defdelegate fill_shape(socket), to: Load
end
