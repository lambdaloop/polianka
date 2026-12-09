defmodule PoliankaWeb.SessionLive.Load do
  @moduledoc """
  Mount and live-patch loading of the session page: assigns shape, the concurrent reads, the dead-render snapshot.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.{Read.Jobs, RootCards}
  alias PoliankaWeb.SessionLive.LiveText
  alias PoliankaWeb.SessionLive.{Model, Streaming, Transcript}
  import PoliankaWeb.Components.Data, only: [g: 2]

  @jobs_tick_ms 30_000
  on_mount PoliankaWeb.CardPop
  # first paint: the newest @first entries only; older pages load on scroll-up (hook TxStick)
  @first 20
  # the dead render's reads are kept this long for the connected mount of the same page
  @snap_ms 10_000

  def blank(nid) do
    [
      nid: nid,
      node: nil,
      error: nil,
      cursor: nil,
      more: false,
      empty: true,
      top: nil,
      tx_error: nil,
      pending: [],
      # per page: what is on it (a switch to another session starts from nothing, nothing carries over)
      shown: MapSet.new(),
      row_cmds: %{},
      shown_users: [],
      partial: nil,
      live: nil,
      live_ms: 0,
      live_top: nil,
      atop: nil,
      live_stalled: false,
      calls: %{},
      asks: [],
      decided: [],
      cards: [],
      card_lo: :unloaded,
      cache_us: %{},
      older_n: 0,
      cmds: [],
      seen_prev: nil,
      seen_now: nil,
      menu_open: false,
      send_error: nil,
      stop_nid: nil,
      page_title: "polianka",
      tname: nil
    ]
  end

  @doc false
  def fill_shape(%{assigns: a} = socket) do
    defaults = blank(a[:nid]) ++ [job_sheet: nil, job_sheet_timer: false, card_pop: nil, card_extra: nil]
    missing = for {k, v} <- defaults, not Map.has_key?(a, k), do: {k, v}
    if missing == [], do: socket, else: Phoenix.Component.assign(socket, missing)
  end

  def switch(socket, nid) do
    old = socket.assigns.nid
    Phoenix.PubSub.unsubscribe(Polianka.PubSub, "node:" <> old)
    Phoenix.PubSub.unsubscribe(Polianka.PubSub, LiveText.topic(old))

    if tid = socket.assigns.node && Model.topic_id(socket.assigns.node) do
      Phoenix.PubSub.unsubscribe(Polianka.PubSub, "topic:" <> tid)
      Phoenix.PubSub.unsubscribe(Polianka.PubSub, "stream:" <> tid)
    end

    socket
    |> assign(blank(nid))
    |> assign(job_sheet: nil, card_pop: nil, card_extra: nil)
    |> assign(order: [])
    |> stream(:entries, [], reset: true)
    |> Streaming.live_clear()
    |> load(nid)
  end

  # Dead render: every read runs concurrently and the result is kept briefly; the connected mount
  # renders that snapshot (no second round of reads before the join reply) and resyncs right after.
  # A prefetch (sidebar hover, `warm/1`) leaves the same kind of snapshot for a live patch.
  def load(socket, nid) do
    socket = assign(socket, :dead, not connected?(socket))

    {snap, resync?} =
      if connected?(socket) do
        case take_snap(nid) || await_warm(nid) do
          nil -> {fetch(nid, snap_on?()), if(snap_on?(), do: :late, else: false)}
          snap -> {snap, true}
        end
      else
        snap = fetch(nid)
        put_snap(nid, snap)
        {snap, false}
      end

    case snap do
      {:ok, %{node: node} = d} ->
        if connected?(socket), do: join(nid, node, resync?)
        fill_later(socket, nid, d.page)

        socket
        |> assign(tname: Model.topic_name_of(d.topic))
        |> assign(Model.head_info(node, nid, d))
        |> assign(cur_topic: Model.topic_id(node))
        |> assign(node: node, page_title: "#{g(node, :name) || nid} · polianka", cards: d.cards, task: Model.task_of(d))
        |> Transcript.apply_page(d.page)
        |> Transcript.apply_asks(d.asks)
        |> Streaming.live_replay()

      {:error, reason} ->
        assign(socket, error: reason)
    end
  end

  defp join(nid, node, resync?) do
    Phoenix.PubSub.subscribe(Polianka.PubSub, "node:" <> nid)
    if tid = Model.topic_id(node), do: Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> tid)
    # live text (native and TS-root streams), this session's only, coalesced (LiveText)
    Phoenix.PubSub.subscribe(Polianka.PubSub, LiveText.topic(nid))
    LiveText.watch(Model.topic_id(node), nid)
    send(self(), :load_cmds)

    unless Process.get(:jobs_ticking),
      do:
        (
          Process.put(:jobs_ticking, true)
          Process.send_after(self(), :jobs_tick, @jobs_tick_ms)
        )

    send(self(), :mark_seen)
    # records pages: a cursor on the home's transcript view, pulled on a timer (nothing when the switch is old)
    send(self(), {:page_cursor, nid})
    if resync? == true, do: send(self(), :resync)
    if resync? == :late, do: late(nid, node)
  end

  @doc "Reads a session's first page ahead of a visit (sidebar hover), unless a fresh snapshot exists."
  def warm(nid) when is_binary(nid) do
    if snap_on?() and take_snap(nid) == nil, do: warm_fetch(nid)
    :ok
  end

  # node first (it names the topic), then everything else at once
  # `late?`: the watches, the "has a report" probe, the subagent copy and the header badge are left out of
  # the first paint and fill in a moment later (`late/2`).
  defp fetch(nid, late? \\ false) do
    with {:ok, node} <- Data.read(:node, [nid]) do
      tid = Model.topic_id(node)
      root = Model.truthy(g(node, :is_root))
      d = gather(jobs(nid, tid, root, late?), 5_000)
      # a live page's header chip comes with the late message; otherwise the badge is computed here
      jb = if late?, do: nil, else: badge(d, nid, node)
      d = d |> Map.put(:topic, Model.slim_topic(d.topic)) |> Map.put(:jb, jb) |> Map.put(:node, node)
      {:ok, Map.update!(d, :cards, &Model.window_cards(&1, d.page))}
    end
  end

  # the reads of the first paint, all at once (see `fetch/2`)
  defp jobs(nid, tid, root, late?) do
    no = fn -> {:error, :no_topic} end

    [
      # only the header facts: the full topic read (every session row) is megabytes on a big topic. A live page
      # reads the topic row alone; otherwise the session rows stay until the badge is computed (`badge/3`).
      topic: if(tid, do: fn -> topic_for(tid, late?) end, else: no),
      watches: if(tid && not late?, do: fn -> Model.own_watches(Data.read(:watches, [tid]), nid) end, else: no),
      page: fn -> Data.read(:transcript, [nid, [before: nil, limit: @first]]) end,
      # a root page reads its topic-wide asks right after paint (apply_asks), so it skips them here
      asks: if(root, do: fn -> {:ok, []} end, else: fn -> Data.read(:open_asks, [nid]) end),
      cards: fn -> memo({:cards, nid}, fn -> RootCards.cards(nid, tid, root) end, scope: tid) end,
      report: if(tid && not root && not late?, do: fn -> Model.report?(tid, nid) end, else: fn -> false end),
      task: fn -> Data.read(:spawn_task, [nid]) end,
      # the subagent rows (a whole-table copy) feed the badge only when it is computed here (not `late?`)
      subs: if(tid && not late?, do: fn -> Jobs.live_subagents(tid) end, else: fn -> [] end)
    ]
  end

  def all_cards(socket) do
    nid = socket.assigns.nid
    tid = Model.topic_id(socket.assigns.node)
    root = Model.truthy(g(socket.assigns.node, :is_root))
    memo({:cards, nid}, fn -> RootCards.cards(nid, tid, root) end, scope: tid)
  end

  # the header's job badge (jobs tick): reads the topic, watches and subagents again
  def job_badge(nid, node, tid) do
    case slim_topic_read(tid) do
      {:ok, %{}} = topic ->
        badge(%{topic: topic, watches: Data.read(:watches, [tid]), subs: Jobs.live_subagents(tid)}, nid, node)

      _ ->
        nil
    end
  end

  # the badge from the topic, watches and subagents a page read already holds: no second read of any of them
  defp badge(%{topic: {:ok, %{} = m}} = d, nid, node) do
    ws =
      case d.watches do
        {:ok, l} when is_list(l) -> l
        _ -> []
      end

    subs = if is_list(d.subs), do: d.subs, else: []
    Jobs.session_jobs(nid, m[:sessions] || [node], Jobs.online?(m[:topic]), ws, subs).badge
  end

  defp badge(_, _, _), do: nil

  # the session rows without effective_access/sandbox/prompt (megabytes on a big topic); stub read modules
  # in tests may only have topic/1
  defp slim_topic_read(tid), do: topic_read(tid, slim: true)

  # a live page's first paint: the topic row alone (`sessions: false`), see `jobs/4`
  defp topic_for(tid, true), do: topic_read(tid, sessions: false)
  defp topic_for(tid, false), do: slim_topic_read(tid)

  defp topic_read(tid, opts) do
    mod = Data.read_mod()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :topic, 2),
      do: Data.read(:topic, [tid, opts]),
      else: Data.read(:topic, [tid])
  end

  # robustness 6: one overall deadline for every read; a slow or failing read gets a placeholder (the page
  # degrades: no cards, a transcript error banner) instead of exiting the mount, which made the client
  # reload and add load to a wedged store.
  @doc false
  def gather(jobs, ms) do
    safe = fn f -> fn -> Polianka.Safe.run(:session_gather, f, :__gather_crash__) end end
    tasks = Enum.map(jobs, fn {k, f} -> {k, Task.async(safe.(f))} end)
    res = Task.yield_many(Enum.map(tasks, &elem(&1, 1)), ms)

    Map.new(Enum.zip(tasks, res), fn {{k, _}, {t, r}} ->
      case r || Task.shutdown(t, :brutal_kill) do
        {:ok, v} when v != :__gather_crash__ -> {k, v}
        _ -> {k, Model.placeholder(k)}
      end
    end)
  end

  # memo for the slow mount reads (topic row, inline cards, report): keyed by code version, dropped on every
  # fold of its topic, see PoliankaWeb.PageCache
  @doc false
  def memo(key, f, opts \\ []) do
    if snap_on?(), do: PoliankaWeb.PageCache.memo(key, f, opts), else: f.()
  end

  def snap_on?, do: Data.read_mod() == PoliankaWeb.Read

  defp put_snap(nid, {:ok, %{node: node}} = snap) do
    if snap_on?(), do: PoliankaWeb.PageCache.put_snap(nid, Model.topic_id(node), snap)
  rescue
    ArgumentError -> :ok
  end

  defp put_snap(_, _), do: :ok

  defp take_snap(nid) do
    if snap_on?(), do: PoliankaWeb.PageCache.take_snap(nid, @snap_ms)
  end

  defp tid_of(node), do: Model.topic_id(node)

  defp late(nid, node) do
    me = self()
    tid = tid_of(node)

    # the header badge comes here too: computed off the LiveView process (Jobs.pop/1 read the whole topic in it)
    Task.start(fn ->
      if tid && snap_on?() do
        watches = Data.read(:watches, [tid])
        report = if(Model.report?(tid, nid), do: true, else: false)
        jb = badge(%{topic: slim_topic_read(tid), watches: watches, subs: Jobs.live_subagents(tid)}, nid, node)
        send(me, {:late, nid, %{topic: nil, watches: watches, report: report, jb: jb}})
      end
    end)
  end

  # one prefetch fetch per session at a time: a click while it runs waits for it (up to @warm_wait_ms) instead of
  # repeating the same reads in the LiveView process
  @warm_wait_ms 400

  defp warm_fetch(nid) do
    if PoliankaWeb.PageCache.warm_claim(nid) do
      try do
        put_snap(nid, fetch(nid))
      after
        PoliankaWeb.PageCache.warm_release(nid)
      end
    end
  end

  defp await_warm(nid, left \\ @warm_wait_ms) do
    if snap_on?() and left > 0 and PoliankaWeb.PageCache.warming?(nid) do
      receive do
      after
        25 -> take_snap(nid) || await_warm(nid, left - 25)
      end
    end
  end

  # a page cut at its size has older rows behind it: a later patch adds them (Transcript.fill_older)
  defp fill_later(socket, nid, page) do
    if connected?(socket) and cut?(page), do: Process.send_after(self(), {:fill_older, nid}, 300)
  end

  defp cut?({:ok, page}), do: length(g(page, :entries) || []) >= @first and g(page, :cursor) != nil
  defp cut?(_), do: false
end
