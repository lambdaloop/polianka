defmodule PoliankaWeb.Sidebar do
  @moduledoc """
  The app shell's left sidebar (port of the Python hub's base.html / _side_tree.html) and the shared
  topic -> session model the home page's tree uses too.

  `on_mount` assigns `:side` (the model) and keeps it fresh: it reloads when a fold changed one of the tables the
  model reads (`{:table_folded, tid, seq, tables, keys}` on "table_folds", see `reload_on?/1`) and when the topic list
  changes (`{:topics_changed}` on "topics"). Pages render it through `PoliankaWeb.Layouts.app side={@side}`.
  """
  use Phoenix.Component
  import Phoenix.LiveView, only: [connected?: 1, attach_hook: 4]
  alias PoliankaWeb.Components.{Data, Jobs}
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.PubSubWatch
  alias PoliankaWeb.Sidebar.Model

  # ------------------------------------------------------------------ lifecycle

  def on_mount(:default, params, _session, socket) do
    # tells Layouts.app this process is a live page that can host the sidebar ⋯ menu component
    Process.put(:plk_side_menu, true)
    # session -> session sidebar clicks patch the live view in place; every other link navigates (no page load)
    Process.put(:plk_side_nav, if(socket.view == PoliankaWeb.SessionLive, do: "patch", else: "redirect"))
    if connected?(socket), do: subscribe()

    socket =
      socket
      |> mount_side()
      |> attach_hook(:side_prefetch, :handle_event, &prefetch/3)
      |> attach_hook(:side_done, :handle_event, &side_done/3)
      |> attach_hook(:side_prefs, :handle_event, &side_prefs_event/3)
      |> assign(:side_hooked, true)
      |> assign(:cur_topic, params_topic(params))
      |> attach_hook(:side_refresh, :handle_info, &side_refresh/2)

    socket = if connected?(socket), do: PubSubWatch.watch(socket), else: socket
    {:cont, socket}
  end

  # "topics" broadcasts are throttled per topic; each LiveView also coalesces them into one
  # reload per @reload_ms, so a busy topic costs one Sidebar.load/0 per page per window.
  @reload_ms 500
  # a sidebar copy younger than this is shared by all pages reloading on the same broadcast
  @shared_ms 400
  # the tables the model reads: topics (rows), sessions (slim), watches, subagents and the output tables of `reported/1`
  @tables ~w(topics sessions watches subagents reports results posts asks intents)

  @doc "Subscribe the calling LiveView to what moves the sidebar model (the topic list and table folds)."
  def subscribe do
    Pages.subscribe("topics")
    Pages.subscribe("table_folds")
    Pages.subscribe(PoliankaWeb.SidebarPrefs.topic())
  end

  @doc "True when a fold announcement (`tables`: a list of table names or `:all`) changed a table the model reads."
  def reload_on?(tables), do: PoliankaWeb.Folded.touches?(tables, @tables)

  @doc false
  def side_refresh({:topics_changed}, s), do: {:halt, schedule_reload(s)}

  # stars, pictures or sentences changed (here or on another device): redraw from the shared prefs
  def side_refresh({:side_prefs, _}, s), do: {:halt, put_side(s, s.assigns[:side])}

  def side_refresh({:table_folded, _tid, _seq, tables, _keys}, s) do
    if reload_on?(tables), do: {:halt, schedule_reload(s)}, else: {:halt, s}
  end

  def side_refresh(:side_reload, s) do
    s = s |> assign(:side_reload_pending, false) |> refresh_side(@shared_ms)
    if Code.ensure_loaded?(s.view) and function_exported?(s.view, :handle_info, 2), do: {:cont, s}, else: {:halt, s}
  end

  def side_refresh(_, s), do: {:cont, s}

  defp schedule_reload(s) do
    if s.assigns[:side_reload_pending] do
      s
    else
      Process.send_after(self(), :side_reload, @reload_ms)
      assign(s, :side_reload_pending, true)
    end
  end

  # hover on a session link: read its first page now so the click renders from the snapshot
  @doc false
  def prefetch("prefetch", %{"href" => "/n/" <> nid}, s) do
    nid = nid |> String.split(["/", "?", "#"], parts: 2) |> hd()
    if nid != "" and connected?(s), do: Task.start(fn -> PoliankaWeb.SessionLive.warm(nid) end)
    {:halt, s}
  end

  def prefetch(_, _, s), do: {:cont, s}

  # Completed sessions are most of the sidebar (211 of 237 here, 80% of its HTML) and hidden until "show completed"
  # is pressed, so they are only rendered for the topics the browser asked for (its SideTree hook sends the
  # list it keeps in localStorage on mount and on every toggle). Everything else ships without them.
  @doc false
  def side_done("side_done", %{"keys" => keys}, s) when is_list(keys) do
    open = keys |> Enum.filter(&is_binary/1) |> Enum.take(200) |> MapSet.new()
    {:halt, s |> assign(:side_done_open, open) |> put_side(s.assigns[:side])}
  end

  def side_done(_, _, s), do: {:cont, s}

  # Stars, topic pictures and sentences (PoliankaWeb.SidebarPrefs, the same on every device)
  # change one row of the page, not the model: they are clicked here, saved, and redrawn from the shared copy.
  @doc false
  def side_prefs_event("side_star", %{"id" => id}, s) when is_binary(id) do
    alias PoliankaWeb.SidebarPrefs, as: P

    r =
      if byte_size(id) in 1..80 do
        P.toggle_star(id)
      else
        {:error, :bad_id}
      end

    {:halt, s |> prefs_result(r) |> put_side(s.assigns[:side])}
  end

  def side_prefs_event("side_pic", %{"tid" => tid, "pic" => pic}, s) when is_binary(tid) and is_binary(pic) do
    {:halt, s |> prefs_result(PoliankaWeb.SidebarPrefs.set_pic(tid, pic)) |> put_side(s.assigns[:side])}
  end

  def side_prefs_event("side_note", %{"tid" => tid, "text" => text}, s) when is_binary(tid) and is_binary(text) do
    {:halt, s |> prefs_result(PoliankaWeb.SidebarPrefs.set_note(tid, text)) |> put_side(s.assigns[:side])}
  end

  def side_prefs_event(_, _, s), do: {:cont, s}

  defp prefs_result(s, {:error, _}),
    do:
      Phoenix.LiveView.push_event(s, "toast", %{kind: "err", text: "Could not save that change. Try again in a moment."})

  defp prefs_result(s, _), do: s

  # the model with each topic flagged for whether its completed sessions get rendered (see side_done/3),
  # and carrying the shared prefs (stars, pictures, sentences)
  defp put_side(s, side) when is_list(side) do
    open = s.assigns[:side_done_open] || MapSet.new()
    prefs = PoliankaWeb.SidebarPrefs.get()
    side = order_side(side, s.assigns[:side_order])

    s
    |> assign(:side_order, Enum.map(side, & &1[:id]))
    |> assign(
      :side,
      Enum.map(side, fn t -> t |> Map.put(:done_open, MapSet.member?(open, t[:key])) |> Map.put(:prefs, prefs) end)
    )
  end

  defp put_side(s, side), do: assign(s, :side, side)

  @doc """
  Topics in the order Lili last acted in them (`PoliankaWeb.TopicTouch`), newest first. A page keeps the
  order it opened with (`order`: the ids it shows) so a refresh never moves a row under her pointer; a topic
  new to the page goes on top. The next page load sorts again.
  """
  def order_side(side, order) when is_list(order) do
    rank = order |> Enum.with_index() |> Map.new()
    {known, new} = Enum.split_with(side, &Map.has_key?(rank, &1[:id]))
    PoliankaWeb.TopicTouch.sort(new) ++ Enum.sort_by(known, &rank[&1[:id]])
  end

  def order_side(side, _), do: PoliankaWeb.TopicTouch.sort(side)

  # live-navigation attributes for a sidebar link (what `<.link navigate|patch>` renders)
  defp nav(href) do
    mode = if Regex.match?(~r{^/n/[^/?#]+$}, href), do: Process.get(:plk_side_nav, "redirect"), else: "redirect"
    [{"data-phx-link", mode}, {"data-phx-link-state", "push"}]
  end

  defp params_topic(%{"tid" => tid}), do: tid
  defp params_topic(_), do: nil

  # accessible name of the header jobs button (no state words, just the count)
  defp jobs_title(0), do: "No jobs running"
  defp jobs_title(1), do: "Running jobs in 1 session"
  defp jobs_title(n), do: "Running jobs in #{n} sessions"

  # ------------------------------------------------------------------ model

  @doc "Topics (not archived) with their sessions: `[%{topic summary, sessions: [row]}]`. Never raises."
  def load, do: elem(load_status(), 0)

  @doc """
  `{model, complete?}`: complete? is false when the topic list or some topic did not load in time
  (cold start: topic servers still replaying). Pages then retry with `:side_reload`.
  """
  def load_status do
    case Pages.read(:topics, []) do
      {:ok, topics} ->
        res =
          topics
          |> Enum.reject(&Data.g(&1, :archived))
          |> Task.async_stream(fn t -> {t, Model.sessions(Data.g(t, :id))} end,
            timeout: 2_500,
            on_timeout: :kill_task,
            max_concurrency: 16
          )
          |> Enum.map(fn
            {:ok, {t, {mgr, ss}}} -> Model.model_topic(t, mgr, ss)
            _ -> nil
          end)

        ok = Enum.reject(res, &is_nil/1)
        {Enum.sort_by(ok, & &1.newest, :desc), length(ok) == length(res)}

      _ ->
        {[], false}
    end
  end

  # ------------------------------------------------------------------ cache
  #
  # The model costs one topic-server round trip set per topic (~100 ms warm, seconds on a cold start)
  # and every page mounts twice (dead render + connected), so it is shared through ETS:
  #  * dead render: any cached copy (however old), or an empty sidebar plus a background fill;
  #    the HTML never waits for the sidebar
  #  * connected mount: the cached copy, then a `:side_reload` right after the join if it is older
  #    than @fresh_ms (or missing)
  #  * `:side_reload` (topic events, retries): reuses a copy younger than @shared_ms, so N open
  #    pages reloading on the same broadcast cost one load
  # Only for the real read module: test stubs always load directly.
  @fresh_ms 2_000
  @cache :polianka_web_page_cache

  defp mount_side(s) do
    if cache?() do
      case cache_get() do
        {at, val} ->
          s = s |> put_side(elem(val, 0)) |> assign(:side_retries, 0)
          if connected?(s) and (now_ms() - at > @fresh_ms or not elem(val, 1)), do: reload_soon(s), else: s

        nil ->
          if connected?(s),
            do: s |> assign(:side, []) |> reload_soon(),
            else:
              (
                warm_async()
                assign(s, :side, [])
              )
      end
    else
      load_into(s)
    end
  end

  defp reload_soon(s) do
    if s.assigns[:side_reload_pending] do
      s
    else
      send(self(), :side_reload)
      assign(s, :side_reload_pending, true)
    end
  end

  @doc false
  def cached_status(max_age) do
    if cache?() do
      case cache_get() do
        {at, val} when is_integer(max_age) -> if now_ms() - at <= max_age, do: val, else: fill()
        _ -> fill()
      end
    else
      load_status()
    end
  end

  @doc "Drop the shared sidebar copy (tests, admin)."
  def invalidate,
    do:
      (
        try do
          :ets.delete(@cache, :side)
        rescue
          ArgumentError -> true
        end

        :ok
      )

  defp fill do
    val = load_status() |> keep_unloaded(cache_get())

    try do
      :ets.insert(@cache, {:side, now_ms(), val})
    rescue
      ArgumentError -> true
    end

    persist(val)
    val
  end

  # While topics are still replaying (cold start, store busy) a load misses some of them:
  # keep the last known copy of each missing topic instead of dropping it from the page.
  @doc false
  def keep_unloaded({side, false}, {_, {prev, _}}) when is_list(prev) do
    have = MapSet.new(side, & &1.id)
    old = for t <- prev, is_map(t), not MapSet.member?(have, t[:id]), do: Map.put(t, :stale, true)
    {Enum.sort_by(side ++ old, &(&1[:newest] || ""), :desc), false}
  end

  def keep_unloaded(val, _), do: val

  # ------------------------------------------------------------------ persisted copy
  #
  # The ETS copy dies with the node, so a restart showed an empty page until every topic
  # server replayed. A complete model is written to <data_dir>/web/sidebar.etf (at most every
  # 10 s) and loaded back at boot as an old, incomplete copy: pages render it at once and
  # reload it live as the topic servers come up.
  @persist_every_ms 10_000

  defp persist_path do
    case Polianka.Config.get(:data_dir) do
      d when is_binary(d) -> Path.join([d, "web", "sidebar.etf"])
      _ -> nil
    end
  end

  defp persist({side, true}) do
    with path when is_binary(path) <- persist_path(),
         last =
           (case :ets.lookup(@cache, :side_persisted_at) do
              [{_, t}] -> t
              _ -> nil
            end),
         true <- is_nil(last) or now_ms() - last > @persist_every_ms do
      :ets.insert(@cache, {:side_persisted_at, now_ms()})
      File.mkdir_p!(Path.dirname(path))
      Polianka.Persist.put_bytes!(:sidebar_pref, path, :erlang.term_to_binary(%{v: 1, side: side}))
    end

    :ok
  rescue
    _ -> :ok
  end

  defp persist(_), do: :ok

  @doc "Boot: load the persisted sidebar model into the shared cache as a stale copy."
  def restore(path \\ nil) do
    with path when is_binary(path) <- path || persist_path(),
         {:ok, bin} <- File.read(path),
         %{v: 1, side: side} when is_list(side) <- :erlang.binary_to_term(bin, [:safe]) do
      side = Enum.map(side, &Map.put(&1, :stale, true))
      :ets.insert(@cache, {:side, now_ms() - 3_600_000, {side, false}})
      {:ok, length(side)}
    else
      _ -> :none
    end
  rescue
    _ -> :none
  end

  # one background fill at a time
  defp warm_async do
    lock = {:side_lock, div(now_ms(), 5_000)}

    if (try do
          :ets.insert_new(@cache, {lock})
        rescue
          ArgumentError -> false
        end),
       do:
         Task.start(fn ->
           fill()

           try do
             :ets.delete(@cache, lock)
           rescue
             ArgumentError -> true
           end
         end)
  end

  defp cache_get do
    case :ets.lookup(@cache, :side) do
      [{_, at, val}] -> {at, val}
      _ -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp cache?, do: Pages.read_mod() == PoliankaWeb.Read and :ets.whereis(@cache) != :undefined
  defp now_ms, do: System.monotonic_time(:millisecond)

  @retries 30
  # cold start: keep reloading until every topic loaded (bounded)
  defp load_into(s, max_age \\ nil) do
    {side, complete} = cached_status(max_age)
    n = s.assigns[:side_retries] || 0

    if not complete and connected?(s) and n < @retries and not (s.assigns[:side_reload_pending] || false) do
      Process.send_after(self(), :side_reload, Polianka.Config.get(:sidebar_retry_ms))
      s |> put_side(side) |> assign(:side_retries, n + 1) |> assign(:side_reload_pending, true)
    else
      s |> put_side(side) |> assign(:side_retries, if(complete, do: 0, else: n))
    end
  end

  # ---- model (pure helpers live in Sidebar.Model)

  defdelegate topic_offline?(a1, a2), to: Model
  defdelegate live?(a1), to: Model
  defdelegate disp(a1), to: Model
  defdelegate state_word(a1), to: Model
  defdelegate active_rows(a1), to: Model
  defdelegate active_counts(a1), to: Model
  defdelegate sub_line(a1), to: Model
  defdelegate model_topic(a1, a2, a3), to: Model
  defdelegate rel_stale(a1, a2, a3 \\ DateTime.utc_now(), a4 \\ nil), to: Model
  defdelegate model_tag(a1), to: Model
  defdelegate access_pending?(a1), to: Model
  defdelegate now(a1, a2, a3), to: Model
  defdelegate flatten(a1), to: Model
  defdelegate money(a1), to: Model
  defdelegate money(a1, a2), to: Model

  # ------------------------------------------------------------------ components

  attr :name, :string, required: true
  attr :class, :string, default: "icon"

  def icon(assigns) do
    ~H"""
    <svg class={@class} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{icon_body(@name)}</svg>
    """
  end

  @icon_paths %{
    "search" => ~s(<circle cx="11" cy="11" r="7"/><path d="m21 21-4.3-4.3"/>),
    "bell" => ~s(<path d="M6 8a6 6 0 0 1 12 0c0 7 3 9 3 9H3s3-2 3-9"/><path d="M10.3 21a1.94 1.94 0 0 0 3.4 0"/>),
    "more" => ~s(<circle cx="5" cy="12" r="1.2"/><circle cx="12" cy="12" r="1.2"/><circle cx="19" cy="12" r="1.2"/>),
    "sun" =>
      ~s(<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/>),
    "moon" => ~s(<path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/>),
    "menu" => ~s(<path d="M4 6h16M4 12h16M4 18h16"/>),
    "x" => ~s(<path d="M18 6 6 18M6 6l12 12"/>),
    "topic" => ~s(<path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/>),
    "chev" => ~s(<path d="m9 6 6 6-6 6"/>),
    "lock" => ~s(<rect x="4" y="11" width="16" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/>),
    "clip" =>
      ~s(<path d="m21.44 11.05-9.19 9.19a6 6 0 0 1-8.49-8.49l9.19-9.19a4 4 0 0 1 5.66 5.66l-9.2 9.19a2 2 0 0 1-2.83-2.83l8.49-8.48"/>),
    "job" => ~s(<rect x="3" y="4" width="18" height="16" rx="2"/><path d="m7 9 3 3-3 3M13 15h4"/>),
    "pause" => ~s(<rect x="6" y="5" width="4" height="14" rx="1"/><rect x="14" y="5" width="4" height="14" rx="1"/>),
    "star" => ~s(<path d="m12 3 2.7 5.6 6.1.9-4.4 4.3 1 6.1L12 17l-5.4 2.9 1-6.1L3.2 9.5l6.1-.9z"/>)
  }

  defp icon_body(n), do: Phoenix.HTML.raw(Map.get(@icon_paths, n, ""))

  attr :st, :string, required: true

  def dot(assigns) do
    ~H"""
    <span class={"dot s-#{dot_state(@st)}"} role="img" aria-label={String.replace(@st, "_", " ")}></span>
    """
  end

  # a session that is starting up draws the working dot (there is no starting dot style)
  defp dot_state("starting"), do: "working"
  defp dot_state(st), do: st

  attr :side, :list, default: nil
  attr :cur_topic, :string, default: nil

  @doc "The <aside id=side> contents."
  def side(assigns) do
    side = assigns.side || []
    prefs = (side != [] && hd(side)[:prefs]) || PoliankaWeb.SidebarPrefs.empty()
    now_us = div(System.os_time(:microsecond), 60_000_000) * 60_000_000
    view = Model.side_view(side, prefs, now_us)

    assigns =
      assigns
      |> assign(:tree, side)
      |> assign(:view, view)
      |> assign(:prefs, prefs)
      |> assign(:star, MapSet.new(prefs.starred))
      |> assign(:now_us, now_us)

    ~H"""
    <div class="side-head">
      <a class="brand" href="/" aria-label="polianka home" {nav("/")}><span class="mark" aria-hidden="true"></span><span class="brand-name">polianka</span></a>
      <span class="conn" role="status"></span>
      <button type="button" class={["btn ghost icon-btn side-jobs", @view.jobs == 0 && "idle"]} id="side-jobs-btn" popovertarget="side-jobs-pop" aria-label={jobs_title(@view.jobs)}><span aria-hidden="true">⧗</span><span :if={@view.jobs > 0} class="sj-n">{@view.jobs}</span></button>
      <button type="button" class="btn ghost icon-btn side-close" data-drawer-close aria-label="Close menu"><.icon name="x" /></button>
    </div>
    <div id="side-jobs-pop" class="sj-pop" popover="auto" role="dialog" aria-label="Running jobs">
      <p class="sj-h">Running jobs<span :if={@view.jobs > 0}> · {@view.jobs} {if @view.jobs == 1, do: "session", else: "sessions"}</span></p>
      <ul :if={@view.running != []} class="sj-list">
        <li :for={r <- @view.running}>
          <a class="sj-name" href={r.s.href} {nav(r.s.href)}>{r.s.name}</a>
          <span class="sj-c">{r.jb.n}</span>
        </li>
      </ul>
      <p :if={@view.running == []} class="sj-none">Nothing running.</p>
    </div>
    <form class="side-search" action="/search" method="get" role="search">
      <.icon name="search" />
      <input id="topq" name="q" type="search" placeholder="Search" autocomplete="off" aria-label="Search" />
    </form>
    <div id="side-tree" class="sb-tree" role="tree" aria-label="Topics and sessions" phx-hook="SideTree">
      <div class="sb-pin">
        <.topic_strip tree={@tree} prefs={@prefs} cur_topic={@cur_topic} />
        <.filters view={@view} />
      </div>
      <p class="sb-fempty" data-f="need">Nothing waiting. Enjoy the quiet.</p>
      <p class="sb-fempty" data-f="jobs">Nothing running.</p>
      <p class="sb-fempty" data-f="old">All visited today.</p>
      <p class="sb-fempty" data-f="star">Star a session to find it here.</p>
      <p class="sb-fempty" data-f="recent">Nothing opened yet.</p>
      <.topic_node :for={t <- @tree} t={t} star={@star} view={@view} now_us={@now_us} />
    </div>
    <.side_foot cur_topic={@cur_topic} />
    """
  end

  attr :tree, :list, required: true
  attr :prefs, :map, required: true
  attr :cur_topic, :string, default: nil

  # One small picture per topic, in the list's order (it wraps to a second line when it must).
  # Tap: the list scrolls to that topic and opens it. Orange pip: a session of that topic needs you.
  # The outline of the topic you are in is drawn by the page script from the selected row.
  # Each picture is a link to the topic's own page, so a tap still does something on a page whose
  # script predates the strip (the script turns the tap into the jump instead).
  defp topic_strip(assigns) do
    ~H"""
    <div class="sb-strip" id="side-strip" role="group" aria-label="Jump to a topic">
      <a :for={t <- @tree} href={t.alt || t.href} class={["sj", to_string(t.id) == to_string(@cur_topic) && "on"]} data-jt={t.key} data-tip={strip_title(t)} {nav(t.alt || t.href)} aria-label={strip_title(t)}>
        <img :if={PoliankaWeb.SidebarPrefs.topic_view(@prefs, t.id).pic} src={PoliankaWeb.SidebarPrefs.topic_view(@prefs, t.id).pic} alt="" width="20" height="20" />
        <span :if={strip_need(t) > 0} class="pip" aria-hidden="true"></span>
      </a>
    </div>
    """
  end

  defp strip_need(t), do: t.need + if(t.status in ["needs_you", "errored"], do: 1, else: 0)

  defp strip_title(t) do
    case strip_need(t) do
      0 -> t.name
      n -> "#{t.name} · #{n} need you"
    end
  end

  attr :view, :map, required: true

  defp filters(assigns) do
    ~H"""
    <div class="sb-pills" role="group" aria-label="Filter sessions">
      <button type="button" class="pill" data-filter="star" aria-pressed="false" aria-label="Starred sessions"><.icon name="star" class="pi" /> <b>{@view.star}</b></button>
      <button type="button" class="pill" data-filter="need" aria-pressed="false">Needs you <b>{@view.need}</b></button>
      <button type="button" class="pill" data-filter="jobs" aria-pressed="false">Jobs <b>{@view.jobs}</b></button>
      <button type="button" class="pill" data-filter="old" aria-pressed="false">Unvisited 1d+ <b>{@view.old}</b></button>
      <button type="button" class="pill" data-filter="recent" aria-pressed="false">Recent <b>{@view.recent_n}</b></button>
    </div>
    """
  end

  attr :tid, :any, required: true
  attr :prefs, :map, required: true
  attr :size, :string, default: "m"

  @doc "A topic's picture; a button, pressing it opens the picker (data-tpic marks every copy of it)."
  def tpic(assigns) do
    assigns = assign(assigns, :tv, PoliankaWeb.SidebarPrefs.topic_view(assigns.prefs, assigns.tid))

    ~H"""
    <button type="button" class={["tpic", "tp-#{@size}"]} data-tpic={@tid} tabindex="-1" aria-label="Change this topic's picture"><img :if={@tv.pic} src={@tv.pic} alt="" width="38" height="38" /></button>
    """
  end

  attr :s, :map, required: true

  # the left dot: the status colour, hollow while the session has running jobs (Model.left_kind/1, has_jobs?/1).
  # An idle session with no jobs draws no dot; its blank slot keeps the row width.
  defp ldot(assigns) do
    k = Model.left_kind(assigns.s)
    jobs? = Model.has_jobs?(assigns.s)
    blank? = k == :idle and not jobs?

    label =
      cond do
        blank? -> nil
        jobs? -> "Jobs running"
        true -> ldot_label(k)
      end

    assigns = assigns |> assign(:k, k) |> assign(:jobs?, jobs?) |> assign(:blank?, blank?) |> assign(:label, label)

    ~H"""
    <span class={["ldot", "lk-#{@k}", @jobs? && "hollow", @blank? && "blank"]} role={@label && "img"} aria-label={@label} aria-hidden={@blank? && "true"}></span>
    """
  end

  # the ⧗ marker shows exactly when the session is in the Jobs filter and its dot is hollow (Model.has_jobs?/1)
  defp job_badge(s), do: if(Model.has_jobs?(s), do: Jobs.of(s))

  defp ldot_label(:done), do: "Done"
  defp ldot_label(:ask), do: "Waiting on you"
  defp ldot_label(:errored), do: "Stuck"
  defp ldot_label(:working), do: "Working"
  defp ldot_label(:idle), do: "Idle"

  attr :t, :map, required: true
  attr :star, :any, required: true
  attr :view, :map, required: true
  attr :now_us, :integer, required: true

  defp topic_node(assigns) do
    assigns = topic_assigns(assigns)

    ~H"""
    <div class={["sb-node sb-topic", @t.kids != [] && "has-kids", Map.get(@t, :unread) == :report && "unread"]} data-key={@t.key} data-need={@t.need > 0 && "1"} data-f={@topic_f} role="none">
      <div class="sb-row topic">
        <button :if={@t.kids != []} type="button" class="tw" tabindex="-1" aria-hidden="true"><.icon name="chev" /></button>
        <span :if={@t.kids == []} class="tw-sp" aria-hidden="true"></span>
        <.tpic tid={@t.id} prefs={@prefs} />
        <a class="lbl" href={@t.alt || @t.href} data-alt={@t.alt && @t.href} role="treeitem" tabindex="-1" {nav(@t.alt || @t.href)}>
          <span class="name">{@t.name}</span>
          <span :if={Map.get(@t, :rel_stale)} class="stale-dot" aria-label="Stale: root offline"></span>
        </a>
        <span :if={@attn > 0} class="tbadge">{@attn}</span>
        <span :if={@n_open > 0} class="tcount">{@n_open}</span>
        <button type="button" class="sb-more" tabindex="-1" aria-label={"Topic menu for #{@t.name}"}
          phx-click={Phoenix.LiveView.JS.push("open_topic", value: %{tid: to_string(@t.id), name: @t.name, manager: Map.get(@t, :manager) && to_string(@t.manager)}, target: "#side-smenu")}>⋯</button>
      </div>
      <div :if={@note} class="sb-tnote">{@note}</div>
      <div :if={@t.kids != []} class="sb-kids" role="group">
        <.sess :for={s <- @open} s={s} star={@star} view={@view} now_us={@now_us} />
        <.done_toggle :if={@done_top} t={@t} open={true} />
        <%= if @grouped do %>
          <%= for g <- @grouped do %>
            <div class="sb-day sb-done" role="none">{Model.day_label(hd(g))} · {length(g)}</div>
            <.sess :for={s <- g} s={s} star={@star} view={@view} now_us={@now_us} />
          <% end %>
        <% else %>
          <.sess :for={s <- @shown_done} s={s} star={@star} view={@view} now_us={@now_us} />
        <% end %>
        <.done_toggle :if={@t.n_done > 0} t={@t} open={@done_on} />
      </div>
    </div>
    """
  end

  # the per-topic assigns the topic row and its completed list read
  defp topic_assigns(assigns) do
    t = assigns.t
    prefs = t[:prefs] || PoliankaWeb.SidebarPrefs.empty()
    done_on? = t[:done_open] == true
    {open, done} = Enum.split_with(t.kids, &(not &1.done))
    # a starred or unseen finished session is never folded away
    shown_done =
      if done_on?,
        do: done,
        else: Enum.filter(done, &(MapSet.member?(assigns.star, to_string(&1.id)) or Map.get(&1, :unread) != nil))

    grouped = if done_on? and t.n_done > 6, do: Enum.chunk_by(done, &Model.day_label/1), else: nil
    attn = t.need + Map.get(t, :fail, 0) + if(t.status == "errored", do: 1, else: 0)

    assigns
    |> assign(:prefs, prefs)
    |> assign(:open, open)
    |> assign(:shown_done, shown_done)
    |> assign(:grouped, grouped)
    |> assign(:done_on, done_on?)
    |> assign(:done_top, done_on? and t.n_done > 0)
    |> assign(:attn, attn)
    |> assign(:n_open, t.n - t.n_done)
    |> assign(:note, PoliankaWeb.SidebarPrefs.topic_view(prefs, t.id).note)
    |> assign(:topic_f, if(t.status in ["needs_you", "errored"], do: "need", else: ""))
  end

  # the show or hide completed control: one row, shown above and below a topic's completed list
  attr :t, :map, required: true
  attr :open, :boolean, required: true

  defp done_toggle(assigns) do
    ~H"""
    <div class="sb-donetog">
      <button type="button" class="sb-donebtn" data-done-toggle={@t.id}>{if @open, do: "hide", else: "show"} completed ({@t.n_done})</button>
    </div>
    """
  end

  attr :cur_topic, :string, default: nil

  defp side_foot(assigns) do
    ~H"""
    <div class="side-foot">
      <details class="menu up" id="more-menu" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
        <summary class="btn ghost"><.icon name="more" /><span>More</span></summary>
        <div class="menu-pop">
          <div :if={@cur_topic} class="menu-sec">This topic</div>
          <a :for={{path, label} <- topic_links()} :if={@cur_topic} href={"/t/#{@cur_topic}/#{path}"}>{label}</a>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/settings"} id="menu-topic-settings">Topic settings</a>
          <div class="menu-sec">Everything</div>
          <a href="/inbox" id="menu-inbox">All questions</a>
          <a href="/table" id="menu-table">Table</a>
          <a href="/settings">Settings</a>
          <a href="/">Home</a>
        </div>
      </details>
      <button type="button" id="theme-btn" class="btn ghost icon-btn" title="Toggle theme" aria-label="Toggle theme">
        <span class="t-dark"><.icon name="sun" /></span><span class="t-light"><.icon name="moon" /></span>
      </button>
    </div>
    """
  end

  defp topic_links do
    [
      {"overview", "Overview"},
      {"results", "Results"},
      {"ledger", "Ledger"},
      {"watches", "Watches"},
      {"media", "Media"},
      {"cost", "Cost"},
      {"grants", "Grants"}
    ]
  end

  attr :n, :map, required: true

  @doc "The right-hand mark of a session row, shapes only, and only for what the user should look at: amber dot (waiting on you), blue 6px dot (report changed), green dot (the session declared its whole task done, only your complete is left), faint small dot (turn ended, not opened yet). Nothing for a working, idle or failed session."
  def mark(assigns) do
    c = elem(Model.state_word(assigns.n), 0)

    # the green dot is the only right-side mark of a declared-done session: it outranks the blue report and faint ended dots, never an ask (waiting on you)
    c = if c != "ask" and Map.get(assigns.n, :declared_done) == true, do: "declared", else: c
    assigns = assign(assigns, :c, c)

    ~H"""
    <span :if={@c == "ask"} class="rk ask" role="img" aria-label="Waiting on you"></span>
    <span :if={@c == "report"} class="rk rep" role="img" aria-label="Report changed"></span>
    <span :if={@c == "declared"} class="rk dn" role="img" aria-label="Done, waiting for you to complete"></span>
    <span :if={@c == "ended"} class="rk ud" role="img" aria-label="Turn ended, not opened yet"></span>
    """
  end

  attr :s, :map, required: true
  attr :star, :any, required: true
  attr :view, :map, required: true
  attr :now_us, :integer, required: true

  defp sess(assigns) do
    s = assigns.s
    id = to_string(s.id)
    starred = MapSet.member?(assigns.star, id)
    old = Model.unvisited?(s, assigns.now_us)

    f =
      [
        Model.need_you?(s) && "need",
        Model.has_jobs?(s) && "jobs",
        starred && "star",
        old && "old",
        MapSet.member?(assigns.view.recent, id) && "recent"
      ]
      |> Enum.filter(& &1)
      |> Enum.join(" ")

    assigns =
      assigns
      |> assign(:id, id)
      |> assign(:starred, starred)
      |> assign(:old, old)
      |> assign(:f, f)

    ~H"""
    <div class={["sb-node sb-sess", @s.kids != [] && "has-kids", @s.done && "sb-done", @starred && "is-star", @old && "stale", @s.status == "needs_you" && "askrow"]}
      data-key={@s.key} data-need={@s.status == "needs_you" && "1"} data-f={@f} role="none">
      <div class="sb-row sess">
        <button :if={@s.kids != []} type="button" class="tw" tabindex="-1" aria-hidden="true"><.icon name="chev" /></button>
        <span :if={@s.kids == []} class="tw-sp" aria-hidden="true"></span>
        <.ldot s={@s} />
        <a class="lbl" href={@s.href} role="treeitem" tabindex="-1" {nav(@s.href)}><span class="name">{@s.name}</span></a>
        <button type="button" class={["ri star", @starred && "on"]} phx-click="side_star" phx-value-id={@id} aria-pressed={to_string(@starred)} aria-label={"Star #{@s.name}"}><.icon name="star" /></button>
        <Jobs.marker badge={job_badge(@s)} nid={to_string(@id)} name={to_string(@s.name)} tabindex="-1" />
        <button type="button" class="sb-more" tabindex="-1" aria-label={"More for #{@s.name}"}
          phx-click={Phoenix.LiveView.JS.push("open", value: %{id: @id}, target: "#side-smenu")}>⋯</button>
        <.mark n={@s} />
      </div>
      <div :if={@s.kids != []} class="sb-kids" role="group"><.sess :for={k <- @s.kids} s={k} star={@star} view={@view} now_us={@now_us} /></div>
    </div>
    """
  end

  @doc "The picture picker (one per page, opened from any picture): tabs per set; the faces are built by the page script from data-sets when a tab is first shown."
  def picker(assigns) do
    sets = PoliankaWeb.Pics.sets()

    assigns =
      assign(assigns, sets: sets, json: JSON.encode!(Map.new(sets, fn {set, _label, names} -> {set, names} end)))

    ~H"""
    <div id="side-pick" class="pk" hidden phx-update="ignore" role="dialog" aria-label="Choose a picture" data-sets={@json}>
      <div class="pk-tabs" role="tablist">
        <button :for={{{set, label, _}, i} <- Enum.with_index(@sets)} type="button" role="tab" class={["pk-tab", i == 0 && "on"]} data-set={set}>{label}</button>
      </div>
      <div :for={{{set, _label, _names}, i} <- Enum.with_index(@sets)} class="pk-grid" data-set={set} hidden={i != 0}></div>
    </div>
    """
  end

  defp refresh_side(s, max_age) do
    PoliankaWeb.Sidebar.Fill.refresh(s, @cache, max_age, &fill/0, &load_into(&1, max_age))
  end
end
