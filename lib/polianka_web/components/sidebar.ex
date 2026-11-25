defmodule PoliankaWeb.Sidebar do
  @moduledoc """
  The app shell's left sidebar (port of the Python hub's base.html / _side_tree.html) and the shared
  topic -> session model the home page's tree uses too.

  `on_mount` assigns `:side` (the model) and keeps it fresh on `{:events, _}` from the "topics" PubSub
  topic. Pages render it through `PoliankaWeb.Layouts.app side={@side}`.
  """
  use Phoenix.Component
  import Phoenix.LiveView, only: [connected?: 1, attach_hook: 4]
  alias PoliankaWeb.HomeLive.Pages

  @running ~w(working waiting_watch starting)

  # ------------------------------------------------------------------ lifecycle

  def on_mount(:default, params, _session, socket) do
    # tells Layouts.app this process is a live page that can host the sidebar ⋯ menu component
    Process.put(:plk_side_menu, true)
    # session -> session sidebar clicks patch the live view in place; every other link navigates (no page load)
    Process.put(:plk_side_nav, if(socket.view == PoliankaWeb.SessionLive, do: "patch", else: "redirect"))
    if connected?(socket), do: Pages.subscribe("topics")

    socket =
      socket
      |> mount_side()
      |> attach_hook(:side_prefetch, :handle_event, &prefetch/3)
      |> attach_hook(:side_done, :handle_event, &side_done/3)
      |> assign(:side_hooked, true)
      |> assign(:cur_topic, params_topic(params))
      |> attach_hook(:side_refresh, :handle_info, &side_refresh/2)

    {:cont, socket}
  end

  # "topics" broadcasts are throttled per topic; each LiveView also coalesces them into one
  # reload per @reload_ms, so a busy topic costs one Sidebar.load/0 per page per window.
  @reload_ms 500
  # a sidebar copy younger than this is shared by all pages reloading on the same broadcast
  @shared_ms 400
  @doc false
  def side_refresh({:topics_changed}, s) do
    if s.assigns[:side_reload_pending] do
      {:halt, s}
    else
      Process.send_after(self(), :side_reload, @reload_ms)
      {:halt, assign(s, :side_reload_pending, true)}
    end
  end

  def side_refresh(:side_reload, s) do
    s = s |> assign(:side_reload_pending, false) |> load_into(@shared_ms)
    if Code.ensure_loaded?(s.view) and function_exported?(s.view, :handle_info, 2), do: {:cont, s}, else: {:halt, s}
  end

  def side_refresh(_, s), do: {:cont, s}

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

  # the model with each topic flagged for whether its completed sessions get rendered (see side_done/3)
  defp put_side(s, side) when is_list(side) do
    open = s.assigns[:side_done_open] || MapSet.new()
    assign(s, :side, Enum.map(side, &Map.put(&1, :done_open, MapSet.member?(open, &1[:key]))))
  end

  defp put_side(s, side), do: assign(s, :side, side)

  # live-navigation attributes for a sidebar link (what `<.link navigate|patch>` renders)
  defp nav(href) do
    mode = if Regex.match?(~r{^/n/[^/?#]+$}, href), do: Process.get(:plk_side_nav, "redirect"), else: "redirect"
    [{"data-phx-link", mode}, {"data-phx-link-state", "push"}]
  end

  defp params_topic(%{"tid" => tid}), do: tid
  defp params_topic(_), do: nil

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
          |> Enum.reject(&Pages.g(&1, :archived))
          |> Task.async_stream(fn t -> {t, sessions(Pages.g(t, :id))} end,
            timeout: 2_500, on_timeout: :kill_task, max_concurrency: 16)
          |> Enum.map(fn
            {:ok, {t, {mgr, ss}}} -> model_topic(t, mgr, ss)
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
          if connected?(s), do: s |> assign(:side, []) |> reload_soon(), else: (warm_async(); assign(s, :side, []))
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
  def invalidate, do: (try do :ets.delete(@cache, :side) rescue ArgumentError -> true end; :ok)

  defp fill do
    val = load_status() |> keep_unloaded(cache_get())
    try do :ets.insert(@cache, {:side, now_ms(), val}) rescue ArgumentError -> true end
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
    case Application.get_env(:polianka, :data_dir) do
      d when is_binary(d) -> Path.join([d, "web", "sidebar.etf"])
      _ -> nil
    end
  end

  defp persist({side, true}) do
    with path when is_binary(path) <- persist_path(),
         last = (case :ets.lookup(@cache, :side_persisted_at) do [{_, t}] -> t; _ -> nil end),
         true <- is_nil(last) or now_ms() - last > @persist_every_ms do
      :ets.insert(@cache, {:side_persisted_at, now_ms()})
      tmp = path <> ".tmp#{System.unique_integer([:positive])}"
      File.mkdir_p!(Path.dirname(path))
      File.write!(tmp, :erlang.term_to_binary(%{v: 1, side: side}))
      File.rename!(tmp, path)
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

    if (try do :ets.insert_new(@cache, {lock}) rescue ArgumentError -> false end),
      do: Task.start(fn -> fill(); try do :ets.delete(@cache, lock) rescue ArgumentError -> true end end)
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

  @retry_ms 2_000
  @retries 30
  # cold start: keep reloading until every topic loaded (bounded)
  defp load_into(s, max_age \\ nil) do
    {side, complete} = cached_status(max_age)
    n = s.assigns[:side_retries] || 0

    if not complete and connected?(s) and n < @retries and not (s.assigns[:side_reload_pending] || false) do
      Process.send_after(self(), :side_reload, @retry_ms)
      s |> put_side(side) |> assign(:side_retries, n + 1) |> assign(:side_reload_pending, true)
    else
      s |> put_side(side) |> assign(:side_retries, if(complete, do: 0, else: n))
    end
  end

  defp sessions(tid) do
    case Pages.read(:topic, [tid, [slim: true]]) do
      {:ok, %{sessions: ss0} = m} ->
        ss = Enum.filter(ss0, &(Pages.g(&1, :archived_at) in [nil, ""]))
        offline = topic_offline?(tid, m[:topic])

        # watches + sub-agents + swarm workers + bg tasks (TS jobs.badge)
        ws =
          case Pages.read(:watches, [tid]) do
            {:ok, l} when is_list(l) -> l
            _ -> []
          end

        jobs = PoliankaWeb.Read.Jobs.badges(ss0, not offline, ws, PoliankaWeb.Read.Jobs.subagents(tid))
        reps = reported(tid)

        {m[:manager],
         Enum.map(ss, fn s ->
           id = Pages.g(s, :id)
           jb = Map.get(jobs, to_string(id))
           stamps = Map.get(reps, to_string(id))

           Map.merge(s, %{
             "_jobs" => (jb && jb.n) || 0,
             "_jb" => jb,
             "_offline" => offline,
             "_report" => stamps != nil,
             "_rev" => Enum.find_value(stamps || [], fn {:revn, n} -> n; _ -> nil end),
             "_unread" => PoliankaWeb.Unread.state(id, Pages.g(s, :last_turn_at), str(Pages.g(s, :status)) in @running, stamps || [])
           })
         end)}

      _ ->
        {nil, []}
    end
  end

  @doc """
  Whether a topic's sessions show as paused. A running topic server is the truth (a
  connected root or an up native edge); the projection's `online` column can be a stale
  quit replayed after the newer hello (TS a8a3413), so it is only used when no topic
  server runs.
  """
  def topic_offline?(tid, row) do
    case live_online(tid) do
      nil -> Pages.g(row || %{}, :online) in [0, false]
      online -> not online
    end
  end

  defp live_online(tid) do
    case Polianka.Topic.whereis(tid) do
      pid when is_pid(pid) ->
        try do
          case GenServer.call(pid, :info, 300) do
            {:ok, %{online: o}} -> o
            {:ok, %{connected: c}} -> c
            _ -> nil
          end
        catch
          :exit, _ -> nil
        end

      _ ->
        nil
    end
  end

  # Sessions with output (TS outputs.reportable): `%{nid => [{:item | :rev, iso}]}` for a report, result, post,
  # ask or intent. The stamps are the report changes `PoliankaWeb.Unread` compares with the last visit.
  defp reported(tid) do
    for {tb, key, kind, at} <- [
          {"reports", :session, :rev, :updated_at},
          {"results", :node, :item, :created_at},
          {"posts", :node, :item, :created_at},
          {"asks", :node, nil, nil},
          {"intents", :node, nil, nil}
        ],
        {:ok, l} when is_list(l) <- [Pages.read(:table, [tid, tb])],
        r <- l,
        not (tb == "posts" and Pages.g(r, :result_id) not in [nil, ""]),
        v = Pages.g(r, key) || Pages.g(r, :session),
        reduce: %{} do
      acc ->
        stamp =
          cond do
            tb == "reports" -> [{:rev, str(Pages.g(r, at))}, {:revn, Pages.g(r, :rev)}]
            kind -> [{kind, str(Pages.g(r, at))}]
            true -> []
          end

        Map.update(acc, to_string(v), stamp, &(stamp ++ &1))
    end
  end

  defp str(nil), do: ""
  defp str(v) when is_binary(v), do: v
  defp str(v), do: to_string(v)

  @doc "A row is live (shows working) while its turn runs, a job it waits on runs, or it is starting up."
  def live?(s) do
    st = disp(s)
    st not in ["complete"] and (st in @running or jobs(s) > 0 or str(Pages.g(s, :status)) in @running)
  end

  @doc "Display status of a session row (TS display_status)."
  def disp(s) do
    st =
      case str(Pages.g(s, :status)) do
        "waiting_ask" -> "needs_you"
        "" -> "idle"
        st -> st
      end

    if Pages.g(s, :_offline) == true and st not in ~w(stopped complete), do: "paused", else: st
  end

  defp jobs(s), do: Pages.g(s, :_jobs) || 0

  # nil | :report | :ended (PoliankaWeb.Unread): report changed, or a turn ended, since it was last opened
  defp unread_kind(s), do: (Pages.g(s, :_unread) || %{})[:kind]

  @doc """
  The one state word on a session row, most urgent first: `{class, label}` for
  ask (waiting on you) > report (new/changed report) > ended (turn ended, not looked at) >
  failed > working > done > paused > idle.
  """
  def state_word(n) do
    cond do
      # a ✔ session is finished: no ask, report or ended mark, never in the Active box
      Map.get(n, :done) == true -> {"done", "done"}
      n.status == "needs_you" -> {"ask", "ask"}
      Map.get(n, :unread) == :report -> {"report", "report"}
      Map.get(n, :unread) == :ended -> {"ended", "ended"}
      n.status == "errored" -> {"failed", "failed"}
      n.live -> {"working", "working"}
      n.done -> {"done", "done"}
      n.status == "paused" -> {"idle", "paused"}
      true -> {"idle", "idle"}
    end
  end

  @doc """
  The sessions the Active box lists, across every topic: `%{s, topic, cls}` with `cls` one of
  ask > report/ended (unseen) > working, in that order (stable inside a class).
  """
  def active_rows(side) do
    rank = %{"ask" => 0, "report" => 1, "ended" => 1, "working" => 2}

    for t <- side, s <- flatten(t.kids), not Map.get(s, :done, false), {cls, _} = state_word(s), Map.has_key?(rank, cls) do
      %{s: s, topic: t.name, cls: cls}
    end
    |> Enum.sort_by(&Map.fetch!(rank, &1.cls))
  end

  @doc "Counts for the Active box header: `{ask, unseen, working}` (each session counted once)."
  def active_counts(rows) do
    f = Enum.frequencies_by(rows, & &1.cls)
    {Map.get(f, "ask", 0), Map.get(f, "report", 0) + Map.get(f, "ended", 0), Map.get(f, "working", 0)}
  end

  @doc "The grey second line of an Active box row."
  def sub_line(%{s: s, cls: cls}) do
    case cls do
      "ask" -> "waiting on you"
      "report" -> "report#{if s[:rep_rev], do: " v#{s.rep_rev}"} · #{max(s[:rep_new] || 0, 1)} new"
      "ended" -> "turn ended #{ago_phrase(s[:turn_at])}"
      _ -> s[:now] || "working"
    end
  end

  defp ago_phrase(ts) do
    case Pages.ago(ts) do
      "" -> "recently"
      "now" -> "just now"
      a -> a <> " ago"
    end
  end

  def model_topic(t, mgr, ss) do
    tid = Pages.g(t, :id)
    mrow = Enum.find(ss, &(Pages.g(&1, :id) == mgr))
    rest = Enum.reject(ss, &(Pages.g(&1, :id) == mgr))
    ids = MapSet.new(rest, &Pages.g(&1, :id))

    by_parent =
      Enum.group_by(rest, fn s ->
        p = Pages.g(s, :parent)
        if p && MapSet.member?(ids, p), do: p, else: :top
      end)

    kids = build(by_parent, :top, 2)
    all = flatten(kids)
    mgr_n = mrow && node(mrow, by_parent, 1, nil)
    cnt = fn f -> Enum.count(all, f) + if(mgr_n && f.(mgr_n), do: 1, else: 0) end
    newest = Enum.map([mrow | rest] |> Enum.reject(&is_nil/1), &str(Pages.g(&1, :created_at))) |> Enum.max(fn -> "" end)

    %{
      id: tid,
      key: "t:#{tid}",
      kind: "topic",
      name: Pages.g(t, :title) || Pages.g(t, :slug) || tid,
      href: "/t/#{tid}",
      alt: mgr && "/n/#{mgr}",
      manager: mgr,
      status: (mrow && disp(mrow)) || "idle",
      online: Pages.g(t, :online),
      attention: Pages.g(t, :attention),
      cost: Pages.g(t, :cost_usd),
      at: (mrow && at(mrow)) || Pages.g(t, :updated_at),
      kids: kids,
      n: length(all),
      n_done: Enum.count(all, & &1.done),
      need: Enum.count(all, &(&1.status == "needs_you")) + if(mrow && disp(mrow) == "needs_you", do: 1, else: 0),
      n_unseen: cnt.(&(&1.unread == :report)),
      unread: mgr_n && mgr_n.unread,
      fail: Enum.count(all, &(&1.status == "errored")),
      running: Enum.filter(all, & &1.live) ++ manager_live(mrow, by_parent),
      hot: Enum.any?(all, &(&1.live or &1.status == "needs_you")),
      newest: newest,
      rel_stale: rel_stale(t, rest, DateTime.utc_now(), not topic_offline?(tid, t)),
      level: 1
    }
  end

  @live_st ~w(running starting working waiting_ask needs_you)
  @no_root_ms 600_000

  @doc """
  B31 (TS c5159ab no_root): an offline topic whose root left for more than 10 minutes while
  non-root sessions are still marked live looks stale: `{kind, tip}` or nil. Online version skew
  ("stale"/"older") is reported by the topic page head.
  """
  def rel_stale(t, rest, now \\ DateTime.utc_now(), online \\ nil) do
    live = Enum.filter(rest, &(str(Pages.g(&1, :status)) in @live_st))
    # the live topic server (connected root or an up native edge) is the truth; the projection column can lag
    online = if is_nil(online), do: Pages.g(t, :online) in [1, true], else: online

    if not online and live != [] and old?(Pages.g(t, :updated_at), now) do
      {"no_root", "Root offline with #{length(live)} live session(s): relaunch the topic to resume them"}
    end
  end

  defp old?(at, now) do
    case DateTime.from_iso8601(str(at)) do
      {:ok, d, _} -> DateTime.diff(now, d, :millisecond) > @no_root_ms
      _ -> false
    end
  end

  defp manager_live(nil, _), do: []

  defp manager_live(m, by_parent) do
    n = node(m, by_parent, 1, nil)
    if n.live, do: [%{n | kids: []}], else: []
  end

  defp build(by_parent, key, level) do
    by_parent
    |> Map.get(key, [])
    |> Enum.sort_by(&{disp(&1) == "complete", invert(str(Pages.g(&1, :created_at)))})
    |> Enum.map(&node(&1, by_parent, level, nil))
  end

  # sort newest first inside an ascending sort_by
  defp invert(s), do: s |> String.to_charlist() |> Enum.map(&(-&1))

  defp node(s, by_parent, level, _tid) do
    id = Pages.g(s, :id)
    st = disp(s)
    kids = build(by_parent, id, level + 1)
    {now, kind} = now(s, st, jobs(s))

    %{
      id: id,
      key: "s:#{id}",
      kind: "session",
      name: Pages.g(s, :name) || Pages.g(s, :title) || id,
      topic: Pages.g(s, :topic),
      href: "/n/#{id}",
      status: st,
      done: st == "complete",
      jobs: jobs(s),
      jb: Pages.g(s, :_jb),
      report: Pages.g(s, :_report) == true and Pages.g(s, :is_root) not in [true, 1],
      unread: unread_kind(s),
      declared_done: st != "complete" and Pages.g(s, :declared_done_at) not in [nil, ""],
      rep_new: (Pages.g(s, :_unread) || %{})[:n] || 0,
      rep_rev: Pages.g(s, :_rev),
      turn_at: Pages.g(s, :last_turn_at),
      live: live?(s),
      hot: (st != "complete" and (st in @running or jobs(s) > 0 or st == "needs_you")) or Enum.any?(kids, & &1.hot),
      now: now,
      now_kind: kind,
      at: at(s),
      cost: Pages.g(s, :rollup_cost) || Pages.g(s, :cost_usd),
      kids: kids,
      level: level
    }
  end

  # the row says which model runs (or will run): the served/planned one, else jcode's default, never "?"
  @doc false
  def model_tag(s) do
    m = case blank(Pages.g(s, :model)) do nil -> "default model"; m -> m |> to_string() |> String.split("/") |> List.last() end
    case blank(Pages.g(s, :thinking)) do nil -> m; t -> "#{m} · #{t}" end
  end

  @doc "An allowed access change waits for the session's sandbox relaunch (projection: sandbox.access_pending)."
  def access_pending?(s) do
    case Pages.g(s, :sandbox) do
      %{} = m -> m["access_pending"] == true or m[:access_pending] == true
      b when is_binary(b) and b != "" -> match?({:ok, %{"access_pending" => true}}, JSON.decode(b))
      _ -> false
    end
  end

  defp at(s), do: Pages.g(s, :last_activity_at) || Pages.g(s, :updated_at) || Pages.g(s, :created_at)

  @doc false
  def now(s, st, jobs) do
    d = blank(Pages.g(s, :status_detail))
    raw = str(Pages.g(s, :status))

    cond do
      access_pending?(s) -> {"access pending", "wait"}
      st == "needs_you" -> {"waiting on you", "wait"}
      st == "errored" -> {Enum.join(Enum.reject(["failed", d], &is_nil/1), " · "), "fail"}
      raw == "starting" -> {"working", "live"}
      raw == "working" -> {d || "working", "live"}
      raw == "waiting_watch" or jobs > 0 -> {d || "waiting on a job", "live"}
      true -> {one_line(Pages.g(s, :last_update)) || blank(Pages.g(s, :outcome)) || d, "take"}
    end
  end

  defp one_line(v) when is_binary(v) and v != "" do
    l = v |> String.split("\n", parts: 2) |> hd() |> String.trim()
    if String.length(l) > 160, do: String.slice(l, 0, 159) <> "…", else: blank(l)
  end

  defp one_line(_), do: nil

  defp blank(v) when v in [nil, ""], do: nil
  defp blank(v) when is_binary(v), do: v |> String.split("\n") |> hd() |> String.slice(0, 160)
  defp blank(v), do: to_string(v)

  def flatten(nodes), do: Enum.flat_map(nodes, &[&1 | flatten(&1.kids)])

  @doc "Money like TS: '' / '<$0.01' / '$0.42' / '$4.1' / '$123'."
  def money(v) when is_number(v) and v > 0 do
    cond do
      v < 0.01 -> "<$0.01"
      v < 1 -> "$" <> :erlang.float_to_binary(v / 1, decimals: 2)
      v < 100 -> "$" <> :erlang.float_to_binary(v / 1, decimals: 1)
      true -> "$#{round(v)}"
    end
  end

  def money(_), do: ""

  @doc "Like money/1 but `zero` instead of '' for a missing or zero amount (the header cost button always shows something)."
  def money(v, zero) do
    case money(v) do
      "" -> zero
      s -> s
    end
  end

  # ------------------------------------------------------------------ components

  attr :name, :string, required: true
  attr :class, :string, default: "icon"

  def icon(assigns) do
    ~H"""
    <svg class={@class} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{icon_body(@name)}</svg>
    """
  end

  defp icon_body(n) do
    Phoenix.HTML.raw(
      case n do
        "search" -> ~s(<circle cx="11" cy="11" r="7"/><path d="m21 21-4.3-4.3"/>)
        "bell" -> ~s(<path d="M6 8a6 6 0 0 1 12 0c0 7 3 9 3 9H3s3-2 3-9"/><path d="M10.3 21a1.94 1.94 0 0 0 3.4 0"/>)
        "fold" -> ~s(<path d="m7 20 5-5 5 5"/><path d="m7 4 5 5 5-5"/>)
        "unfold" -> ~s(<path d="m7 15 5 5 5-5"/><path d="m7 9 5-5 5 5"/>)
        "more" -> ~s(<circle cx="5" cy="12" r="1.2"/><circle cx="12" cy="12" r="1.2"/><circle cx="19" cy="12" r="1.2"/>)
        "sun" -> ~s(<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/>)
        "moon" -> ~s(<path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/>)
        "menu" -> ~s(<path d="M4 6h16M4 12h16M4 18h16"/>)
        "x" -> ~s(<path d="M18 6 6 18M6 6l12 12"/>)
        "topic" -> ~s(<path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/>)
        "chev" -> ~s(<path d="m9 6 6 6-6 6"/>)
        "lock" -> ~s(<rect x="4" y="11" width="16" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/>)
        "clip" -> ~s(<path d="m21.44 11.05-9.19 9.19a6 6 0 0 1-8.49-8.49l9.19-9.19a4 4 0 0 1 5.66 5.66l-9.2 9.19a2 2 0 0 1-2.83-2.83l8.49-8.48"/>)
        "job" -> ~s(<rect x="3" y="4" width="18" height="16" rx="2"/><path d="m7 9 3 3-3 3M13 15h4"/>)
        "pause" -> ~s(<rect x="6" y="5" width="4" height="14" rx="1"/><rect x="14" y="5" width="4" height="14" rx="1"/>)
        _ -> ""
      end
    )
  end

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
    all = Enum.flat_map(side, & &1.kids) |> flatten()
    assigns =
      assigns
      |> assign(:tree, side)
      |> assign(:n_need, Enum.sum(Enum.map(side, & &1.need)))
      |> assign(:n_fail, Enum.count(all, &(&1.status == "errored")))
      |> assign(:act, active_rows(side))
      |> assign(:cnt, active_counts(active_rows(side)))

    ~H"""
    <div class="side-head">
      <a class="brand" href="/" aria-label="polianka home" {nav("/")}><span class="mark" aria-hidden="true"></span><span class="brand-name">polianka</span></a>
      <span class="conn" role="status"></span>
      <button type="button" class="btn ghost icon-btn" id="tree-collapse" title="Collapse all" aria-label="Collapse all"><.icon name="fold" /></button>
      <button type="button" class="btn ghost icon-btn" id="tree-expand" title="Expand all" aria-label="Expand all"><.icon name="unfold" /></button>
      <button type="button" class="btn ghost icon-btn side-close" data-drawer-close aria-label="Close menu"><.icon name="x" /></button>
    </div>
    <form class="side-search" action="/search" method="get" role="search">
      <.icon name="search" />
      <input id="topq" name="q" type="search" placeholder="Search" autocomplete="off" aria-label="Search" />
    </form>
    <div id="side-tree" class="sb-tree" role="tree" aria-label="Topics and sessions" phx-hook="SideTree">
      <div class="sb-av closed" id="side-active">
        <button type="button" class="av-h" id="side-active-btn" aria-expanded="false" aria-controls="side-active-list" title="Everything working, waiting on you or not looked at yet">
          <.icon name="chev" class="av-chev" /><span class="av-t">Active</span>
          <span class="av-sum">
            <span :if={elem(@cnt, 0) > 0} class="k-ask" title="waiting on you"><i class="kd"></i><b class="cn">{elem(@cnt, 0)}</b></span>
            <span :if={elem(@cnt, 1) > 0} class="k-new" title="not looked at yet"><i class="kd"></i><b>{elem(@cnt, 1)}</b></span>
            <span :if={elem(@cnt, 2) > 0} class="k-run" title="working"><i class="kd"></i><b>{elem(@cnt, 2)}</b></span>
          </span>
        </button>
        <div class="av-list" id="side-active-list" role="list">
          <a :for={r <- @act} class={["av-row", "c-#{r.cls}"]} role="listitem" href={r.s.href} data-key={"a:" <> r.s.key} {nav(r.s.href)}>
            <span class="st"><.dot st={r.s.status} /></span>
            <span class="av-name" title={sub_line(r)}>{r.s.name}</span>
            <span class="av-topic">{r.topic}</span>
            <.mark n={r.s} />
          </a>
        </div>
      </div>
      <div :for={t <- @tree} class={["sb-node sb-topic", t.kids != [] && "has-kids", Map.get(t, :unread) == :report && "unread"]} data-key={t.key} data-need={t.need > 0 && "1"} role="none">
        <div class="sb-row topic">
          <button :if={t.kids != []} type="button" class="tw" tabindex="-1" aria-hidden="true"><.icon name="chev" /></button>
          <span :if={t.kids == []} class="tw-sp" aria-hidden="true"></span>
          <a class="lbl" href={t.alt || t.href} data-alt={t.alt && t.href} role="treeitem" tabindex="-1" {nav(t.alt || t.href)}>
            <span class="st ti"><.icon name="topic" class="icon t-ic" /><.dot st={t.status} /></span>
            <span class="name">{t.name}</span>
            <span :if={Map.get(t, :rel_stale)} class="stale-dot" title={elem(t.rel_stale, 1)} aria-label="Stale: root offline"></span>
          </a>
          <span :if={t.n > 0} class="sum"><span class="cnt">{t.n}</span></span>
          <button :if={t.manager} type="button" class="sb-more" tabindex="-1" title={"More for the #{t.name} manager…"} aria-label={"More for the #{t.name} manager"}
            phx-click={Phoenix.LiveView.JS.push("open", value: %{id: to_string(t.manager), root: true}, target: "#side-smenu")}>⋯</button>
        </div>
        <div :if={t.kids != []} class="sb-kids" role="group">
          <div class="sb-sess-h"><span aria-hidden="true">sessions · {length(t.kids)}</span></div>
          <.sess :for={s <- visible(t)} s={s} />
          <div :if={t.n_done > 0} class="sb-donetog">
            <button type="button" class="sb-donebtn" data-done-toggle={t.id}>show completed ({t.n_done})</button>
          </div>
        </div>
      </div>
    </div>
    <div class="side-foot">
      <details class="menu up" id="more-menu" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
        <summary class="btn ghost"><.icon name="more" /><span>More</span></summary>
        <div class="menu-pop">
          <div :if={@cur_topic} class="menu-sec">This topic</div>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/overview"}>Overview</a>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/results"}>Results</a>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/ledger"}>Ledger</a>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/watches"}>Watches</a>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/studio"}>Studio</a>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/media"}>Media</a>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/cost"}>Cost</a>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/grants"}>Grants</a>
          <a :if={@cur_topic} href={"/t/#{@cur_topic}/settings"} id="menu-topic-settings">Topic settings</a>
          <div class="menu-sec">Everything</div>
          <a href="/inbox" id="menu-inbox">All questions</a>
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

  defp visible(%{done_open: true, kids: kids}), do: kids
  defp visible(%{kids: kids}), do: Enum.reject(kids, &(&1.done and Map.get(&1, :unread) == nil))

  attr :n, :map, required: true

  @doc "The right-hand mark of a session row, shapes only: amber dot (waiting on you), ringed blue dot (report changed), green dot (the session declared its whole task done, only your complete is left), blue dot (turn ended, not opened yet)."
  def mark(assigns) do
    c = elem(state_word(assigns.n), 0)
    # the green dot is the only right-side mark of a declared-done session: it outranks the blue report and faint ended dots, never an ask (waiting on you)
    c = if c != "ask" and Map.get(assigns.n, :declared_done) == true, do: "declared", else: c
    assigns = assign(assigns, :c, c)

    ~H"""
    <span :if={@c == "ask"} class="rk ask" role="img" aria-label="Waiting on you" title="Waiting on you"></span>
    <span :if={@c == "report"} class="rk rep" role="img" aria-label="Report changed" title={stw_title(@n)}></span>
    <span :if={@c == "declared"} class="rk dn" role="img" aria-label="Done, waiting for you to complete" title="Declared done: nothing left, waiting for you to complete it"></span>
    <span :if={@c == "ended"} class="rk ud" role="img" aria-label="Turn ended, not opened yet" title={stw_title(@n)}></span>
    """
  end

  @doc false
  def stw_title(s) do
    case Map.get(s, :unread) do
      :report -> "Report changed: #{s.rep_new} new since you last opened it"
      :ended -> "A turn ended since you last opened this session"
      _ -> nil
    end
  end

  attr :s, :map, required: true

  defp sess(assigns) do
    ~H"""
    <div class={["sb-node sb-sess", @s.kids != [] && "has-kids", @s.done && "sb-done", @s.done && Map.get(@s, :unread) == nil && "sb-done-hide", Map.get(@s, :unread) == :report && @s.status != "needs_you" && "unread", @s.status == "needs_you" && "askrow"]}
      data-key={@s.key} data-need={@s.status == "needs_you" && "1"} role="none">
      <div class="sb-row sess">
        <button :if={@s.kids != []} type="button" class="tw" tabindex="-1" aria-hidden="true"><.icon name="chev" /></button>
        <span :if={@s.kids == []} class="tw-sp" aria-hidden="true"></span>
        <a class="lbl" href={@s.href} role="treeitem" tabindex="-1" {nav(@s.href)}>
          <span class="st"><%= if @s.done do %><span class="done-ck" aria-hidden="true">✔</span><% else %><.dot st={@s.status} /><% end %></span>
          <span class="name">{@s.name}</span>
        </a>
        <.mark n={@s} />
        <PoliankaWeb.Components.Jobs.marker badge={PoliankaWeb.Components.Jobs.of(@s)} nid={to_string(@s.id)} name={to_string(@s.name)} tabindex="-1" />
        <button type="button" class="sb-more" tabindex="-1" title={"More for #{@s.name}…"} aria-label={"More for #{@s.name}"}
          phx-click={Phoenix.LiveView.JS.push("open", value: %{id: to_string(@s.id)}, target: "#side-smenu")}>⋯</button>
      </div>
      <div :if={@s.kids != []} class="sb-kids" role="group"><.sess :for={k <- @s.kids} s={k} /></div>
    </div>
    """
  end
end
