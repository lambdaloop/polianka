defmodule PoliankaWeb.TopicLive do
  @moduledoc "/t/:tid/overview (and /t/:tid without a manager) : topic head, sessions tree, feed of posts and results (streamed, paged)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic, :tid]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias Polianka.Projection.Inbox
  alias PoliankaWeb.Folded
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.TopicLive.{Overview, ThreadDesc, Threads, ThreadThemes}

  @page 50
  @ov_tick_ms 120_000
  @link_tick_ms 10_000
  @ov_tables ~w(results ledger_entries ledger_status_log reports worktrees sessions inbox_items proposals asks)

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")

    # /t/:tid opens the topic manager's session page, like the hub; this overview lives at /t/:tid/overview.
    with :manager <- socket.assigns[:live_action],
         {:ok, %{manager: mgr}} when is_binary(mgr) <- Pages.read(:topic, [tid]) do
      {:ok, push_navigate(socket, to: "/n/#{mgr}", replace: true)}
    else
      _ -> mount_overview(tid, socket)
    end
    |> merged_redirect()
  end

  # a topic merged into another one points at it (the old links keep working; undo clears merged_into)
  defp merged_redirect({:ok, %{assigns: %{topic: %{topic: %{"merged_into" => into}}}} = socket}) when is_binary(into),
    do: {:ok, push_navigate(socket, to: "/t/#{into}", replace: true)}

  defp merged_redirect(res), do: res

  defp mount_overview(tid, socket) do
    home = machine_home?(tid)

    if connected?(socket) do
      Pages.subscribe("topic:" <> tid)
      # on a machine serving the topic no hub event reaches the page: its readers hint a change in the node
      if home, do: Phoenix.PubSub.subscribe(Polianka.PubSub, Polianka.Machine.Pages.hint_topic(tid))
      Process.send_after(self(), :ov_tick, @ov_tick_ms)
      Process.send_after(self(), :link_tick, 0)
    end

    socket =
      socket
      |> assign(tid: tid, home: home, load_error: nil, cursor: nil, ov_pending: false, folds: MapSet.new())
      |> stream_configure(:feed, dom_id: &"fi-#{g(&1, :id)}")
      |> stream(:feed, [])
      # the topic row and the first feed page are independent reads: run them side by side
      |> then(fn s ->
        feed = Task.async(fn -> Pages.read(:feed, [tid, [before: nil, limit: @page]]) end)
        s |> Pages.assign_read(:topic, :topic, [tid], %{}) |> put_feed(Task.await(feed, 15_000))
      end)
      |> assign(ov: ThreadDesc.cached_ov(tid))
      |> load_ov()

    {:ok,
     assign(socket,
       page_title: title(socket.assigns.topic, tid),
       online: online?(tid, g(socket.assigns.topic, :topic)),
       stale: stale_of(socket.assigns.topic),
       flash_msg: nil,
       link_note: nil
     )}
  end

  defp title(t, tid), do: Pages.topic_title(t, tid)

  # this BEAM is a machine serving the topic's pages: its reads run in the topic's node (PoliankaWeb.Read.Select)
  defp machine_home?(tid),
    do: Pages.read_mod() == PoliankaWeb.Read and PoliankaWeb.Read.Select.machine_topic(tid) != nil

  # Overview tables (spec 2.3) load off the mount path: git log per worktree can take a moment on a cold cache.
  defp load_ov(socket) do
    tid = socket.assigns.tid
    home = socket.assigns[:home] == true
    mod = if home, do: PoliankaWeb.Read.Select, else: Pages.read_mod()
    mgr = g(socket.assigns[:topic], :manager)

    if connected?(socket) and Code.ensure_loaded?(mod) and function_exported?(mod, :overview, 2) do
      socket = assign(socket, :ov_pending, true)

      start_async(socket, :ov, fn -> compute_ov(mod, tid, mgr, home: home) end)
    else
      socket
    end
  end

  @doc """
  Build a topic's Overview (threads with auto themes and stored descriptions) and remember it for the
  next first paint. Also starts a regroup when the topic's chains changed (not on a machine serving the topic,
  `home: true`: the hub's page and warmer do the model work). nil when the read fails.
  """
  def compute_ov(mod \\ Pages.read_mod(), tid, mgr, opts \\ []) do
    case mod.overview(tid, []) do
      {:ok, raw} ->
        sessions = Overview.sessions(raw)
        ledger_themes = Threads.themes(raw[:themes] || [])
        unless opts[:home], do: ThreadThemes.ensure(tid, sessions, mgr, ledger_themes, opts)

        inbox = Inbox.items_for_lili(table_rows(tid, "inbox_items"), table_rows(tid, "asks"))
        raw = raw |> Map.put(:manager, mgr) |> Map.put(:inbox, inbox) |> Map.put(:auto_themes, ThreadThemes.themes(tid))

        ov = Overview.build(raw)
        ov = if is_list(ov[:threads]), do: Map.update!(ov, :threads, &ThreadDesc.attach(&1, tid)), else: ov
        ThreadDesc.put_ov(tid, ov)
        ov

      _ ->
        nil
    end
  end

  defp table_rows(tid, table) do
    case Pages.read(:table, [tid, table]) do
      {:ok, r} when is_list(r) -> r
      _ -> []
    end
  end

  @impl true
  def handle_async(:ov, {:ok, ov}, socket) when is_map(ov) do
    ov = ThreadDesc.keep_shown(ov, socket.assigns[:ov])
    if is_list(ov[:threads]) and socket.assigns[:home] != true, do: ThreadDesc.ensure(socket.assigns.tid, ov.threads)
    {:noreply, assign(socket, ov: ov, ov_pending: false)}
  end

  def handle_async(:ov, _, socket), do: {:noreply, assign(socket, :ov_pending, false)}

  defp load_feed(socket, before),
    do: put_feed(socket, Pages.read(:feed, [socket.assigns.tid, [before: before, limit: @page]]))

  defp put_feed(socket, res) do
    case res do
      {:ok, %{} = page} ->
        items = g(page, :items) || g(page, :entries) || []
        socket |> stream(:feed, items, at: -1) |> assign(:cursor, g(page, :cursor))

      {:ok, items} when is_list(items) ->
        socket |> stream(:feed, items, at: -1) |> assign(:cursor, nil)

      {:error, why} ->
        assign(socket, :load_error, Pages.format_err(why))
    end
  end

  @impl true
  # A claim row opens its session's report.
  def handle_event("pop", %{"id" => id}, socket) do
    case Enum.find((socket.assigns.ov || %{})[:claims] || [], &(&1.id == id)) do
      %{node: n} when is_binary(n) -> {:noreply, push_navigate(socket, to: "/n/#{n}/report")}
      _ -> {:noreply, socket}
    end
  end

  # A claim card ("c:<id>") or a thread's "+N more claims" fold ("m:<thread>") toggles; bodies render only while open.
  def handle_event("fold", %{"k" => k}, socket) do
    f = socket.assigns.folds
    {:noreply, assign(socket, :folds, if(MapSet.member?(f, k), do: MapSet.delete(f, k), else: MapSet.put(f, k)))}
  end

  def handle_event("more", _, socket), do: {:noreply, load_feed(socket, socket.assigns.cursor)}

  # the header ⋯ opens the same topic menu as the sidebar topic ⋯ (hosted by the layout's side menu)
  def handle_event("menu", _, socket) do
    t = socket.assigns.topic
    p = %{"tid" => socket.assigns.tid, "name" => title(t, socket.assigns.tid), "manager" => g(t, :manager)}
    send_update(PoliankaWeb.Controls.SideMenu, id: "side-smenu", open_topic: p)
    {:noreply, socket}
  end

  def handle_event("relaunch", _, socket) do
    msg =
      case (socket.assigns[:actions] || PoliankaWeb.Actions).relaunch_root(socket.assigns.tid) do
        {:ok, _} -> "Relaunch requested: the root reloads when its turn ends."
        {:error, m} -> Pages.format_err(m)
        _ -> "Relaunch requested."
      end

    {:noreply, assign(socket, :flash_msg, msg)}
  end

  @impl true
  def handle_info({:events, events}, socket), do: {:noreply, on_events(socket, events)}

  # table-driven reload (Folded.live?): the overview only when a table it derives from changed
  def handle_info({:folded, _seq, tables, keys}, socket) do
    if Folded.live?(socket.assigns.tid) do
      socket = if Folded.touches_keys?(tables, keys, @ov_tables), do: load_ov(socket), else: socket
      {:noreply, if(Folded.touches_keys?(tables, keys, ~w(topics sessions)), do: refresh_topic(socket), else: socket)}
    else
      {:noreply, socket}
    end
  end

  # Keep titles and descriptions current while the page stays open: re-read the Overview every couple of minutes.
  def handle_info(:ov_tick, socket) do
    Process.send_after(self(), :ov_tick, @ov_tick_ms)
    {:noreply, if(socket.assigns[:ov_pending], do: socket, else: load_ov(socket))}
  end

  # the topic link of a node-owned topic: a parked link or a repaired copy says so on the page, not only in /health
  def handle_info(:link_tick, socket) do
    Process.send_after(self(), :link_tick, @link_tick_ms)
    note = Polianka.TopicLink.Health.note(socket.assigns.tid)
    {:noreply, if(note == socket.assigns[:link_note], do: socket, else: assign(socket, :link_note, note))}
  end

  def handle_info({:thread_desc, name, text}, socket), do: handle_info({:thread_desc, name, text, nil}, socket)

  def handle_info({:thread_desc, name, text, title}, %{assigns: %{ov: %{threads: ths} = ov}} = socket)
      when is_list(ths),
      do: {:noreply, put_thread_desc(socket, ov, name, text, title)}

  # a change in the topic's node (machine pages): reread the topic row and the feed, and the overview when idle
  def handle_info({:page_tick, :hint, tid}, %{assigns: %{tid: tid, home: true}} = socket) do
    socket = socket |> stream(:feed, [], reset: true) |> load_feed(nil) |> refresh_topic()
    {:noreply, if(socket.assigns.ov_pending, do: socket, else: load_ov(socket))}
  end

  def handle_info(_, socket), do: {:noreply, socket}

  # a feed event resets the feed; others reload the overview (unless the folded tables drive it) and the topic row
  defp on_events(socket, events) do
    Polianka.Latency.mark(:liveview, events)
    feedy? = Enum.any?(events, &String.starts_with?(to_string(g(&1, :type)), ["post.", "result."]))
    socket = if feedy?, do: socket |> stream(:feed, [], reset: true) |> load_feed(nil), else: socket
    live = Folded.live?(socket.assigns.tid)

    socket =
      if not live and
           Enum.any?(
             events,
             &String.starts_with?(to_string(g(&1, :type)), [
               "result.",
               "ledger.",
               "report.",
               "worktree",
               "session.",
               "inbox",
               "proposal.",
               "ask."
             ])
           ), do: load_ov(socket), else: socket

    if(live, do: socket, else: refresh_topic(socket))
  end

  defp put_thread_desc(socket, %{threads: ths} = ov, name, text, title) do
    ths =
      Enum.map(ths, fn th ->
        if to_string(th[:name]) == name,
          do: th |> Map.put(:desc, text) |> Map.put(:title, title || th[:title]),
          else: th
      end)

    ov = %{ov | threads: ths}
    ThreadDesc.put_ov(socket.assigns.tid, ov)
    assign(socket, :ov, ov)
  end

  defp refresh_topic(socket) do
    socket = Pages.assign_read(socket, :topic, :topic, [socket.assigns.tid], socket.assigns.topic)

    assign(socket,
      online: online?(socket.assigns.tid, g(socket.assigns.topic, :topic)),
      stale: stale_of(socket.assigns.topic)
    )
  end

  @doc "Kind of a feed item: a post row carrying a result is a result."
  def kind(it), do: if(g(it, :result), do: "result", else: g(it, :kind) || "post")

  def result_id(it), do: g(g(it, :result), :id) || g(it, :result_id) || g(it, :id)
  def text(it), do: g(g(it, :result), :claim) || g(it, :claim) || g(it, :text) || g(it, :takeaway)

  @doc "Build a parent→children tree from session rows."
  def tree(sessions) do
    ids = MapSet.new(sessions, &g(&1, :id))
    by_parent = Enum.group_by(sessions, fn s -> if MapSet.member?(ids, g(s, :parent)), do: g(s, :parent) end)
    build(by_parent, nil, 1)
  end

  defp build(by_parent, parent, level) do
    for s <- Map.get(by_parent, parent, []), do: {s, level, build(by_parent, g(s, :id), level + 1)}
  end

  attr :nodes, :list, required: true
  attr :manager, :any, default: nil
  attr :stats, :map, default: %{}

  def tree_nodes(assigns) do
    ~H"""
    <div :for={{s, level, kids} <- @nodes} class={["ht-node ht-session", g(s, :id) == @manager && "ht-manager"]} data-key={g(s, :id)}>
      <div class="ht-row">
        <a class="ht-lbl" href={"/n/#{g(s, :id)}"} role="treeitem" aria-level={level}>
          <span class={"dot #{g(s, :status)}"} title={g(s, :status)}></span>
          <span class="ht-name">{g(s, :title) || g(s, :name) || g(s, :id)}</span>
        </a>
        <span :if={st = @stats[g(s, :id)]} class="ht-stat small muted">{Overview.line(st)}<span :if={st.last}>{if Overview.line(st) != "", do: " · "}{ago(st.last)}</span></span>
      </div>
      <div class="ht-kids" role="group" :if={kids != []}><.tree_nodes nodes={kids} manager={@manager} stats={@stats} /></div>
    </div>
    """
  end

  attr :nodes, :list, required: true
  attr :manager, :any, default: nil
  attr :stats, :map, default: %{}

  @doc "Sessions table of the topic overview (spec 2.3): last activity, name, claims/commits/done-when, one line, state word; children indented."
  def sess_rows(assigns) do
    ~H"""
    <%= for {s, level, kids} <- @nodes do %>
    <a class={["ov-row", g(s, :id) == @manager && "ov-mgr"]} href={"/n/#{g(s, :id)}"} data-key={g(s, :id)} style={"--lvl:#{level - 1}"}>
      <span class="ov-t">{ago((@stats[g(s, :id)] || %{})[:last] || g(s, :last_update_at))}</span>
      <span class="ov-n"><span class={"dot #{g(s, :status)}"} aria-hidden="true"></span>{g(s, :title) || g(s, :name) || g(s, :id)}<span :if={st = @stats[g(s, :id)]} class="ov-st">{Overview.line(st)}</span></span>
      <span class="ov-l">{g(s, :last_update)}</span>
      <span class={"ov-w ow-#{state_word(g(s, :status)) |> String.downcase() |> String.replace(" ", "-")}"}>{state_word(g(s, :status))}</span>
    </a>
    <.sess_rows :if={kids != []} nodes={kids} manager={@manager} stats={@stats} />
    <% end %>
    """
  end

  @doc "One plain state word per session status."
  def state_word(st) do
    case to_string(st) do
      s when s in ["working", "running", "streaming", "busy", "connecting", "spawning"] -> "Running"
      s when s in ["waiting", "asking", "blocked", "awaiting"] -> "Waiting on you"
      s when s in ["paused", "held", "stopped"] -> "Paused"
      s when s in ["done", "complete", "completed", "finished", "archived", "landed"] -> "Done"
      s when s in ["failed", "error", "crashed"] -> "Failed"
      _ -> "Idle"
    end
  end

  @doc "Header counts: \"2 running · 1 waiting on you · 3 done\"."
  def counts_line(sessions) do
    order = ["Running", "Waiting on you", "Paused", "Idle", "Failed", "Done"]
    f = Enum.frequencies_by(sessions, &state_word(g(&1, :status)))
    order |> Enum.filter(&f[&1]) |> Enum.map_join(" · ", &"#{f[&1]} #{String.downcase(&1)}")
  end

  @recent_s 2 * 86_400

  @doc "Threads shown open: any that runs or waits on Lili, else changed in the last two days (at most 12)."
  def moving(threads, now \\ DateTime.utc_now()) do
    {m, rest} = Enum.split_with(threads, &(&1.state != :quiet))
    m ++ Enum.take(Enum.filter(rest, &recent?(&1.at, now)), max(12 - length(m), 0))
  end

  def quiet(threads, now \\ DateTime.utc_now()), do: threads -- moving(threads, now)

  defp recent?(at, now),
    do:
      (case ts(at) do
         %DateTime{} = d -> DateTime.diff(now, d) < @recent_s
         _ -> false
       end)

  @doc "Threads of the overview, or before it loads, derived from the topic's session rows."
  def threads_of(%{threads: t}, _), do: t
  def threads_of(_, topic), do: Threads.build(g(topic, :sessions) || [], g(topic, :manager))

  def active(ss), do: Enum.reject(ss, &(state_word(g(&1, :status)) == "Done"))
  def done(ss), do: Enum.filter(ss, &(state_word(g(&1, :status)) == "Done"))

  @doc "Head line: \"3 threads moving · 2 wait on you · 4 sessions running\" (before the overview loads, the session counts)."
  def state_line(nil, sessions), do: counts_line(sessions)

  def state_line(ov, sessions) do
    mv = Enum.count(ov.threads, &(&1.state != :quiet))
    run = Enum.count(sessions, &(state_word(g(&1, :status)) == "Running"))
    w = length(ov.waits)

    Enum.join(
      [
        "#{mv} thread#{if mv != 1, do: "s"} moving",
        w > 0 && "#{w} wait#{if w == 1, do: "s"} on you",
        "#{run} session#{if run != 1, do: "s"} running"
      ]
      |> Enum.filter(& &1),
      " · "
    )
  end

  attr :it, :map, required: true
  attr :open, :boolean, default: false

  @doc """
  A thread's claim as one folded line (title, who, when); tapping it opens the full claim card.
  The card is only rendered once opened (the "fold" event), so closed claims cost a summary line.
  """
  def tcl(assigns) do
    ~H"""
    <details class="ov-tcl" data-id={@it.id} open={@open}>
      <summary phx-click="fold" phx-value-k={"c:" <> to_string(@it.id)}><span class="t">{@it.cl.title}</span><span class="s">{@it[:node_name]} · {ago(@it.at)}</span></summary>
      <PoliankaWeb.ReportLive.Components.crow :if={@open} it={@it} />
    </details>
    """
  end

  attr :ds, :list, required: true

  @doc "Decisions table (spec 2.3): agreements and assumptions, newest first, who decided; assumptions link to the chat that holds Override."
  def decisions(assigns) do
    ~H"""
    <section class="rp-b ov-dec" id="ov-decisions" aria-label="Decisions">
      <div class="rp-k">Decisions <span class="muted">· {length(@ds)} · newest first</span></div>
      <div :for={d <- @ds} class={["fb-row", d.assumed && "ov-as"]} data-id={d.id}>
        <span class="fb-t">{d.text}</span>
        <span class="fb-x small muted">{d.who} · {ago(d.at)}<a :if={d.assumed && d.node} class="ov-ovr" href={"/n/#{d.node}"}> · Override ›</a></span>
      </div>
    </section>
    """
  end

  @doc "The manager's session row (for the head's model)."
  def manager_row(topic) do
    m = g(topic, :manager)
    Enum.find(g(topic, :sessions) || [], &(g(&1, :id) == m))
  end

  @doc "Total cost of a topic: the topic row's cost_usd, else the sum of its sessions."
  def cost(t, sessions) do
    case g(t, :cost_usd) do
      c when is_number(c) and c > 0 -> c
      _ -> sessions |> Enum.map(&(g(&1, :cost_usd) || 0)) |> Enum.filter(&is_number/1) |> Enum.sum()
    end
  end

  def usd(c) when is_number(c), do: "$" <> :erlang.float_to_binary(c / 1, decimals: 2)
  def usd(_), do: "$0.00"

  @doc "Online: the running topic server says a root is connected or its native edge is up; without one, the row's online column (1/true)."
  def online?(tid, row) do
    case Polianka.Topic.whereis(tid) do
      pid when is_pid(pid) ->
        try do
          case GenServer.call(pid, :info, 300) do
            {:ok, %{online: o}} -> o == true
            {:ok, %{connected: c}} -> c == true
            _ -> false
          end
        catch
          :exit, _ -> false
        end

      _ ->
        g(row || %{}, :online) in [1, true]
    end
  end

  defp ts(s) when is_binary(s),
    do:
      (case DateTime.from_iso8601(s) do
         {:ok, d, _} -> d
         _ -> nil
       end)

  defp ts(_), do: nil

  defp stale_of(d) do
    t = g(d, :topic)
    no_root(t, g(d, :sessions) || [])
  end

  @doc "B31: an offline topic whose root left long ago with live sessions shows stale with Relaunch (Sidebar.rel_stale/2)."
  def no_root(t, sessions) do
    rest = Enum.reject(sessions, &(g(&1, :is_root) in [1, true]))

    live_online = t && not PoliankaWeb.Sidebar.topic_offline?(g(t, :id), t)

    case t && PoliankaWeb.Sidebar.rel_stale(t, rest, DateTime.utc_now(), live_online) do
      {kind, tip} -> %{kind: kind, tip: tip}
      _ -> nil
    end
  end

  attr :t, :map, required: true
  attr :online, :boolean, default: false
  attr :manager, :any, default: nil
  attr :stale, :any, default: nil

  def head_pills(assigns) do
    ~H"""
    <span id="topic-pills">
      <span class={["chip", if(@online, do: "ok", else: "muted")]} id="online-pill">{if @online, do: "online", else: "offline"}</span>
      <span :if={g(@t, :host)} class="chip" id="host-pill">{g(@t, :host)}</span>
      <span :if={@manager && g(@manager, :model)} class="chip" id="model-pill">{g(@manager, :model)}</span>
      <span :if={is_number(g(@t, :cost_usd))} class="chip" id="cost-pill">{usd(g(@t, :cost_usd))}</span>
      <span :if={@stale} class="chip stale-chip" id="stale-pill" title={@stale.tip}><span class="stale-dot" aria-hidden="true"></span>older release</span>
      <button :if={@stale} type="button" class="btn sm" id="relaunch-now" phx-click="relaunch" title="reload this topic's pi onto the live release when its current turn ends">Relaunch now</button>
    </span>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div class="topic-page" id="topic">
      <PoliankaWeb.SessionLive.shead :if={g(@topic, :manager)} s={Map.merge(%{"is_root" => true, "name" => title(@topic, @tid)}, Map.new(manager_row(@topic) || %{}, fn {k, v} -> {to_string(k), v} end))} nid={g(@topic, :manager)} tid={@tid} tname={title(@topic, @tid)} root={true} online={@online == true}
        tabs={PoliankaWeb.SessionLive.sess_tabs(true, @tid, g(@topic, :manager), true, :overview)} />
      <div class="ov-pills small"><.head_pills t={g(@topic, :topic) || %{}} online={@online == true} manager={manager_row(@topic)} stale={@stale} /></div>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <p :if={assigns[:link_note]} class={"banner small link-#{elem(@link_note, 0)}"} id="link-note">{elem(@link_note, 1)}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <p :if={!@ov && @ov_pending} class="small muted" id="ov-loading">Loading threads…</p>
      <.threads_section :if={ths = (@ov || !@ov_pending) && threads_of(@ov, @topic)} ths={ths} ov={@ov} ov_pending={@ov_pending} topic={@topic} folds={@folds} />
      <PoliankaWeb.ReportLive.Components.claims :if={@ov && @ov.claims != []} cl={@ov.claims} small={true} />
      <.decisions :if={@ov && @ov.decisions != []} ds={@ov.decisions} />
      <div :if={@ov && (@ov[:stale] || []) != []} class="ov-stale" id="ov-stale">
        <p :for={l <- @ov.stale} class="small muted ov-sl"><a href={"/n/#{l.node}/report"}>{l.text}</a></p>
      </div>
      <.feed_fold feed={@streams.feed} cursor={@cursor} />
      <.pages_nav tid={@tid} topic={@topic} />
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end

  attr :ov, :any, default: nil
  attr :ov_pending, :any, default: nil
  attr :topic, :any, default: nil
  attr :folds, :any, default: nil

  attr :ths, :any, default: nil

  defp threads_section(assigns) do
    ~H"""
    <section class="ov-threads tc-a" id="threads" aria-label="Threads">
      <div class="ov-sec">Threads <span>· last change first</span></div>
      <div :for={th <- moving(@ths)} class={["ov-th", th.answer && "key"]} data-key={th.id} style={"--h:#{:erlang.phash2(th.name, 12) * 30}"}>
        <div class="tt"><a class="nm" href={"/n/#{th[:link] || th.id}/report"}>{th[:title] || th.name}</a><span class="s">{ago(th.at)}</span></div>
        <p :if={th[:desc]} class="ov-tdesc">{th.desc}</p>
        <a :if={!th[:desc] && th.answer} class="ans" href={"/r/#{th.answer.id}"}>{th.answer.text}</a>
        <div class="ss">
          <a :for={s <- Enum.take(active(th.sessions), 5)} href={"/n/#{g(s, :id)}"}><span class={"dot #{g(s, :status)}"} aria-hidden="true"></span>{Threads.name(s)} · <span class={"w-" <> (state_word(g(s, :status)) |> String.downcase() |> String.replace(" ", "-"))}>{state_word(g(s, :status))}</span> · {ago(g(s, :last_activity_at) || g(s, :created_at))}</a>
          <div :if={(n = length(active(th.sessions)) - 5) > 0} class="g">+{n} more open</div>
          <div :if={(d = done(th.sessions)) != []} class="g">{length(d)} earlier: {Enum.map_join(Enum.take(d, 4), ", ", &Threads.name/1)}{if length(d) > 4, do: ", …"}</div>
        </div>
        <div :if={(th[:claims] || []) != []} class="ov-tcls">
          <div class="h">Claims · {length(th.claims)}</div>
          <.tcl :for={it <- Enum.take(th.claims, 5)} it={it} open={MapSet.member?(@folds, "c:" <> to_string(it.id))} />
          <details :if={length(th.claims) > 5} class="ov-tmore" open={MapSet.member?(@folds, "m:" <> to_string(th.id))}><summary phx-click="fold" phx-value-k={"m:" <> to_string(th.id)}>+{length(th.claims) - 5} more claims</summary><.tcl :for={it <- MapSet.member?(@folds, "m:" <> to_string(th.id)) && Enum.drop(th.claims, 5) || []} it={it} open={MapSet.member?(@folds, "c:" <> to_string(it.id))} /></details>
        </div>
      </div>
      <details :if={(q = quiet(@ths)) != []} class="ov-fold" id="ov-quiet">
        <summary>Quiet threads · {length(q)}</summary>
        <a :for={th <- q} class="ov-qt" href={"/n/#{th[:link] || th.id}/report"}><span class="nm">{th.name}</span><span :if={length(th.sessions) > 1} class="c">{length(th.sessions)} sessions</span><span class="s">{ago(th.at)}</span></a>
      </details>
    </section>
    """
  end

  attr :feed, :any, default: nil
  attr :cursor, :any, default: nil

  defp feed_fold(assigns) do
    ~H"""
    <details class="ov-feed" id="ov-feed"><summary class="rp-k">Feed · older view <span class="rp-chev" aria-hidden="true">›</span></summary>
      <div id="feed" phx-update="stream">
        <div :for={{dom_id, it} <- @feed} id={dom_id} class={"card feed-item fi-#{kind(it)}"}>
          <span class="chip">{kind(it)}</span>
          <strong :if={g(it, :takeaway) && kind(it) != "result"}>{g(it, :takeaway)}</strong>
          <a :if={kind(it) == "result"} href={"/r/#{result_id(it)}"}>{text(it)}</a>
          <span :if={kind(it) != "result"}>{g(it, :text)}</span>
          <span class="detail small muted">{g(it, :node_name) || g(it, :node)} · {ago(g(it, :at) || g(it, :created_at))}</span>
        </div>
      </div>
      <button :if={@cursor} class="btn" phx-click="more" id="feed-more">Older</button>
    </details>
    """
  end

  attr :tid, :any, default: nil
  attr :topic, :any, default: nil

  defp pages_nav(assigns) do
    ~H"""
    <nav class="subnav ov-pages" aria-label="Topic pages">
      <a href={"/t/#{@tid}/results"}>Results</a>
      <a href={"/t/#{@tid}/ledger"}>Notes</a>
      <a href={"/t/#{@tid}/watches"}>Jobs</a>
      <a href={"/t/#{@tid}/media"}>Media</a>
      <a href={"/t/#{@tid}/cost"}>Cost</a>
      <a href={"/t/#{@tid}/settings"}>Settings</a>
      <a :if={(g(@topic, :spec_url) || g(g(@topic, :topic), :spec_url))} href={(g(@topic, :spec_url) || g(g(@topic, :topic), :spec_url))} id="spec-link">Spec</a>
    </nav>
    """
  end
end
