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
  * ask cards: `Read.open_asks(nid)`, answered with `Actions.answer_ask(id, answer, idem: key)`
  * controls (lane L3b): ModelPicker in the composer bar, SessionMenu behind ⋯
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  on_mount PoliankaWeb.JobSheet
  @jobs_debounce_ms 1_000
  @jobs_tick_ms 30_000
  on_mount PoliankaWeb.CardPop
  import PoliankaWeb.SessionLive.Components
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.SessionLive.LiveText
  import Data, only: [g: 2]

  @page 100
  # first paint: the newest @first entries only; older pages load on scroll-up (hook TxStick)
  @first 40
  @max_dom 1000
  # the dead render's reads are kept this long for the connected mount of the same page
  @snap_ms 10_000

  @impl true
  def mount(%{"nid" => nid}, _session, socket) do
    socket =
      socket
      |> assign(blank(nid))
      |> stream_configure(:entries, dom_id: &entry_dom_id/1)
      |> stream(:entries, [])
      |> stream(:live, [])
      |> attach_hook(:shape_info, :handle_info, &__MODULE__.shape_info/2)
      |> attach_hook(:shape_event, :handle_event, &__MODULE__.shape_event/3)

    {:ok, load(socket, nid)}
  end

  # A sidebar click between sessions is a live patch: same process and DOM (sidebar untouched), the
  # page below is swapped for the new session. The first call (right after mount) and ?job= patches
  # keep the same nid and change nothing here.
  @impl true
  def handle_params(%{"nid" => nid}, _uri, socket) do
    if socket.assigns.nid == nid, do: {:noreply, socket}, else: {:noreply, switch(socket, nid)}
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  defp blank(nid) do
    [nid: nid, node: nil, error: nil, cursor: nil, more: false, empty: true, top: nil, tx_error: nil,
     pending: [], partial: nil, live: nil, live_ms: 0, live_top: nil, atop: nil, live_stalled: false, calls: %{}, asks: [], decided: [], cards: [], card_lo: :unloaded, cache_us: %{}, older_n: 0, cmds: [], seen_prev: nil, seen_now: nil, menu_open: false, send_error: nil, page_title: "polianka", tname: nil]
  end

  # Hot reload can add assigns that a running LV never got from mount (robustness 5): fill any
  # missing default before each callback instead of crashing with KeyError. Remote captures only,
  # so the hooks survive a module reload.
  @doc false
  def shape_info(_msg, socket), do: {:cont, fill_shape(socket)}
  @doc false
  def shape_event(_ev, _params, socket), do: {:cont, fill_shape(socket)}

  @doc false
  def fill_shape(%{assigns: a} = socket) do
    defaults = blank(a[:nid]) ++ [job_sheet: nil, job_sheet_timer: false, card_pop: nil, card_extra: nil]
    missing = for {k, v} <- defaults, not Map.has_key?(a, k), do: {k, v}
    if missing == [], do: socket, else: Phoenix.Component.assign(socket, missing)
  end

  defp switch(socket, nid) do
    old = socket.assigns.nid
    Phoenix.PubSub.unsubscribe(Polianka.PubSub, "node:" <> old)
    Phoenix.PubSub.unsubscribe(Polianka.PubSub, LiveText.topic(old))

    if tid = socket.assigns.node && topic_id(socket.assigns.node) do
      Phoenix.PubSub.unsubscribe(Polianka.PubSub, "topic:" <> tid)
      Phoenix.PubSub.unsubscribe(Polianka.PubSub, "stream:" <> tid)
    end

    socket
    |> assign(blank(nid))
    |> assign(job_sheet: nil, card_pop: nil, card_extra: nil)
    |> stream(:entries, [], reset: true)
    |> live_clear()
    |> load(nid)
  end

  # Dead render: every read runs concurrently and the result is kept briefly; the connected mount
  # renders that snapshot (no second round of reads before the join reply) and resyncs right after.
  # A prefetch (sidebar hover, `warm/1`) leaves the same kind of snapshot for a live patch.
  defp load(socket, nid) do
    socket = assign(socket, :dead, not connected?(socket))

    {snap, resync?} =
      if connected?(socket) do
        case take_snap(nid) do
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
        if connected?(socket) do
          Phoenix.PubSub.subscribe(Polianka.PubSub, "node:" <> nid)
          if tid = topic_id(node), do: Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> tid)
          # live text (native and TS-root streams), this session's only, coalesced (LiveText)
          Phoenix.PubSub.subscribe(Polianka.PubSub, LiveText.topic(nid))
          LiveText.watch(topic_id(node), nid)
          send(self(), :load_cmds)
          unless Process.get(:jobs_ticking), do: (Process.put(:jobs_ticking, true); Process.send_after(self(), :jobs_tick, @jobs_tick_ms))
          send(self(), :mark_seen)
          if resync? == true, do: send(self(), :resync)
          if resync? == :late, do: late(nid, tid_of(node))
        end

        socket
        |> assign(tname: topic_name_of(d.topic))
        |> assign(head_info(node, nid, d))
        |> assign(node: node, page_title: "#{g(node, :name) || nid} · polianka", cards: d.cards, task: task_of(d))
        |> apply_page(d.page)
        |> apply_asks(d.asks)
        |> live_replay()

      {:error, reason} ->
        assign(socket, error: reason)
    end
  end

  @doc "Reads a session's first page ahead of a visit (sidebar hover), unless a fresh snapshot exists."
  def warm(nid) when is_binary(nid) do
    if snap_on?() and take_snap(nid) == nil, do: put_snap(nid, fetch(nid))
    :ok
  end

  # node first (it names the topic), then everything else at once
  # `late?`: the watches and the "has a report" probe (6 more reads, only header chips) are left out of
  # the first paint and fill in a moment later (`late/2`).
  defp fetch(nid, late? \\ false) do
    with {:ok, node} <- Data.read(:node, [nid]) do
      tid = topic_id(node)
      root = truthy(g(node, :is_root))
      no = fn -> {:error, :no_topic} end

      jobs = [
        # only the header facts: the full topic read (every session row) is megabytes on a big topic
        topic: if(tid, do: fn -> slim_topic(memo({:topic, tid}, fn -> slim_topic_read(tid) end, scope: tid)) end, else: no),
        watches: if(tid && not late?, do: fn -> own_watches(Data.read(:watches, [tid]), nid) end, else: no),
        page: fn -> Data.read(:transcript, [nid, [before: nil, limit: @first]]) end,
        # a root page reads its topic-wide asks right after paint (apply_asks), so it skips them here
        asks: if(root, do: fn -> {:ok, []} end, else: fn -> Data.read(:open_asks, [nid]) end),
        cards: fn -> memo({:cards, nid}, fn -> PoliankaWeb.Read.Timeline.cards(nid, tid, root) end, scope: tid) end,
        report: if(tid && not root && not late?, do: fn -> report?(tid, nid) end, else: fn -> false end),
        task: fn -> Data.read(:spawn_task, [nid]) end,
        jb: if(tid, do: fn -> memo({:jb, nid}, fn -> job_badge(nid, node, tid) end, scope: tid, ttl: 5_000, refresh: 1_000) end, else: fn -> nil end)
      ]

      d = gather(jobs, 5_000)
      {:ok, d |> Map.put(:node, node) |> Map.update!(:cards, &window_cards(&1, d.page))}
    end
  end

  # The page holds only the cards of the loaded transcript window (plus open asks); older ones come with
  # "load older" from the full list (`all_cards/1`). A manager chat has megabytes of cards for its topic.
  @doc false
  def window_cards(cards, page) do
    case page do
      {:ok, p} when is_list(cards) ->
        lo = card_lo(g(p, :entries) || [], g(p, :cursor))
        Enum.filter(cards, &card_in_window?(&1, lo))

      _ ->
        cards
    end
  end

  defp all_cards(socket) do
    nid = socket.assigns.nid
    tid = topic_id(socket.assigns.node)
    root = truthy(g(socket.assigns.node, :is_root))
    memo({:cards, nid}, fn -> PoliankaWeb.Read.Timeline.cards(nid, tid, root) end, scope: tid)
  end

  # the header's job badge, from the memoized topic read (Jobs.pop/1 reads the whole topic again)
  defp job_badge(nid, node, tid) do
    with {:ok, %{} = m} <- memo({:topic, tid}, fn -> slim_topic_read(tid) end, scope: tid) do
      ws = case Data.read(:watches, [tid]) do {:ok, l} when is_list(l) -> l; _ -> [] end
      alias PoliankaWeb.Read.Jobs
      Jobs.session_jobs(nid, m[:sessions] || [node], Jobs.online?(m[:topic]), ws, Jobs.subagents(tid)).badge
    else
      _ -> nil
    end
  end

  # the session rows without effective_access/sandbox/prompt (megabytes on a big topic); stub read modules
  # in tests may only have topic/1
  defp slim_topic_read(tid) do
    mod = Data.read_mod()
    if Code.ensure_loaded?(mod) and function_exported?(mod, :topic, 2),
      do: Data.read(:topic, [tid, [slim: true]]),
      else: Data.read(:topic, [tid])
  end

  defp slim_topic({:ok, t}) do
    row = g(t, :topic) || %{}
    {:ok, %{topic: %{name: g(row, :name), title: g(row, :title), online: g(row, :online)}}}
  end

  defp slim_topic(e), do: e

  defp own_watches({:ok, ws}, nid) when is_list(ws), do: {:ok, Enum.filter(ws, &(to_string(g(&1, :owner)) == nid))}
  defp own_watches(e, _), do: e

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
        _ -> {k, placeholder(k)}
      end
    end)
  end

  defp placeholder(:cards), do: []
  defp placeholder(:report), do: false
  defp placeholder(:task), do: nil
  defp placeholder(:jb), do: nil
  defp placeholder(_), do: {:error, :timeout}

  # memo for the slow mount reads (topic row, inline cards, report): keyed by code version, dropped on every
  # fold of its topic, see PoliankaWeb.PageCache
  @doc false
  def memo(key, f, opts \\ []) do
    if snap_on?(), do: PoliankaWeb.PageCache.memo(key, f, opts), else: f.()
  end

  # Data.read wraps results as {:ok, v} or passes v through; old snapshots have no :task
  defp task_of(d) do
    case Map.get(d, :task) do
      {:ok, %{} = t} -> t
      %{"task" => _} = t -> t
      _ -> nil
    end
  end

  defp report?(tid, nid) do
    ~w(reports results posts asks intents)
    |> Task.async_stream(fn tb ->
      key = if tb == "reports", do: :session, else: :node

      case Data.read(:table, [tid, tb]) do
        {:ok, l} when is_list(l) -> Enum.any?(l, &(to_string(g(&1, key) || g(&1, :session)) == nid))
        _ -> false
      end
    end, timeout: 5_000, on_timeout: :kill_task)
    |> Enum.any?(&match?({:ok, true}, &1))
  end

  defp snap_on?, do: Data.read_mod() == PoliankaWeb.Read

  defp put_snap(nid, {:ok, %{node: node}} = snap) do
    if snap_on?(), do: PoliankaWeb.PageCache.put_snap(nid, topic_id(node), snap)
  rescue
    ArgumentError -> :ok
  end

  defp put_snap(_, _), do: :ok

  defp take_snap(nid) do
    if snap_on?(), do: PoliankaWeb.PageCache.take_snap(nid, @snap_ms)
  end

  defp tid_of(node), do: topic_id(node)

  defp late(nid, tid) do
    me = self()

    Task.start(fn ->
      if tid && snap_on?() do
        watches = Data.read(:watches, [tid])
        report = if(report?(tid, nid), do: true, else: false)
        send(me, {:late, nid, %{topic: nil, watches: watches, report: report}})
      end
    end)
  end

  defp topic_id(node) do
    case g(node, :topic) do
      %{} = t -> to_string(g(t, :id))
      nil -> if(t = g(node, :topic_id), do: to_string(t))
      t -> to_string(t)
    end
  end

  defp topic_name_of({:ok, t}) do
    with row when is_map(row) <- g(t, :topic),
         name when not is_nil(name) <- g(row, :name) || g(row, :title) do
      to_string(name)
    else
      _ -> nil
    end
  end

  defp topic_name_of(_), do: nil

  # Header facts the TS hub shows: topic online, armed jobs owned by this session, report present.
  defp head_info(_node, nid, d) do
    online =
      case d.topic do
        {:ok, t} -> g(g(t, :topic) || %{}, :online) not in [0, false]
        _ -> true
      end

    ws =
      case d.watches do
        {:ok, ws} when is_list(ws) -> Enum.filter(ws, &(to_string(g(&1, :owner)) == nid))
        _ -> []
      end

    jb =
      if Map.has_key?(d, :jb) do
        d.jb
      else
        case PoliankaWeb.Read.Jobs.pop(nid) do
          {:ok, j} -> j.badge
          _ -> nil
        end
      end

    jobs = (jb && jb.n) || Enum.count(ws, &(to_string(g(&1, :state)) == "armed"))
    wmap = Map.new(ws, &{to_string(g(&1, :name)), %{id: g(&1, :id), name: g(&1, :name), at: g(&1, :created_at)}})

    %{topic_online: online, jobs: jobs, jb: jb, has_report: d.report == true, wmap: wmap}
  end

  defp topic_name(node) do
    case g(node, :topic) do
      %{} = t -> g(t, :title) || g(t, :name) || g(t, :id)
      _ -> g(node, :topic_name) || g(node, :topic)
    end
  end

  defp load_latest(socket), do: apply_page(socket, Data.read(:transcript, [socket.assigns.nid, [before: nil, limit: @page]]))

  # after a snapshot mount: only what is newer than the snapshot
  defp resync(socket) do
    top = socket.assigns.top

    socket
    |> refresh_node()
    |> apply_page(Data.read(:transcript, [socket.assigns.nid, [before: nil, limit: @page]]), fn e -> top == nil or (g(e, :ord) || 0) > top end)
    |> load_asks()
    |> load_cmds()
  end

  # hub rows 90/103: the session's queued/sent commands (the composer's queue), plus the command of each
  # pending message in any status: a message the edge accepted leaves the queue at once, and its bubble
  # still needs that row to read "queued" rather than "not confirmed"
  defp load_cmds(socket) do
    nid = socket.assigns.nid

    case Data.read(:commands, [nid]) do
      {:ok, cs} when is_list(cs) ->
        keys = pending_keys(socket)

        mine =
          case keys != [] && Data.read(:commands, [nid, [status: ["all"], ids: keys]]) do
            {:ok, xs} when is_list(xs) -> xs
            _ -> []
          end

        load_msg_status(assign(socket, cmds: Enum.uniq_by(cs ++ mine, & &1["id"])))

      _ ->
        socket
    end
  end

  defp pending_keys(socket) do
    (socket.assigns[:pending] || []) |> Enum.flat_map(&[&1[:cid], &1.idem]) |> Enum.filter(&is_binary/1) |> Enum.uniq()
  end

  # the composer's queue lists only commands still open at the hub; no Resend there, a second send would deliver twice
  defp open_cmds(cmds), do: Enum.filter(cmds || [], &(&1["status"] in ["queued", "sent"]))

  defp apply_page(socket, res, keep \\ nil) do
    case res do
      {:ok, page} ->
        entries = g(page, :entries) || []
        first? = socket.assigns.cursor == nil and socket.assigns.empty
        cur = socket.assigns.cursor
        # a refresh never inserts what lies before the first page (it would land at the bottom)
        entries = if first? or not is_number(cur), do: entries, else: Enum.filter(entries, &(not is_number(g(&1, :ord)) or g(&1, :ord) >= cur))
        entries = if keep, do: Enum.filter(entries, keep), else: entries

        if not first? and out_of_order?(entries, socket) do
          socket |> reorder_reset() |> apply_page(res) |> then(fn sk -> Enum.reduce(sk.assigns[:pending] || [], sk, &put_pending(&2, &1)) end)
        else
          apply_entries(socket, page, entries, first?)
        end

      {:error, _} ->
        assign(socket, tx_error: true)
    end
  end

  # B32 (TS 0c776d3): rows are placed by their one position key (ord). A stream insert lands at the bottom, so
  # an entry new to the page whose ord lies below the newest shown one (a late entry stored mid-session) would
  # show out of order: the page rebuilds its newest window in ord order instead (rare; same dom ids, no dupes).
  defp out_of_order?(entries, socket) do
    top = socket.assigns.top
    ids = socket.assigns[:shown] || MapSet.new()

    is_number(top) and
      Enum.any?(entries, fn e -> o = g(e, :ord); is_number(o) and o < top and not MapSet.member?(ids, entry_key(e)) end)
  end

  defp entry_key(e), do: to_string(g(e, :entry_id) || g(e, :id))

  defp shown(socket, entries) do
    ids = for e <- entries, g(e, :entry_id), into: socket.assigns[:shown] || MapSet.new(), do: entry_key(e)
    assign(socket, shown: ids)
  end

  defp think_sums(entries) do
    for e <- entries, to_string(g(e, :kind)) == "thinking" do
      text = to_string(g(g(e, :body) || %{}, :text) || g(e, :text) || "")
      if PoliankaWeb.SessionLive.ThinkSum.line(text) == nil,
        do: PoliankaWeb.SessionLive.ThinkSum.ensure(text, PoliankaWeb.SessionLive.ThinkSum.dom_key(text))
    end

    :ok
  end

  defp reorder_reset(socket) do
    socket
    |> stream(:entries, [], reset: true)
    |> assign(pend_alias: %{})
    |> assign(cursor: nil, empty: true, top: nil, shown: MapSet.new(), vis_n: 0, calls: %{}, older_n: 0, more: false)
  end

  defp apply_entries(socket, page, entries, first?) do
    before = socket.assigns[:shown] || MapSet.new()
    socket = shown(socket, entries)
    entries = PoliankaWeb.Read.Timeline.merge(entries, socket.assigns.cards, complete: first? and g(page, :cursor) == nil, open_last: first?)
    {paired, socket} = pair(entries, socket, page)
    {paired, socket} = adopt_pending(paired, socket, before)
    socket = Enum.reduce(paired, socket, &stream_insert(&2, :entries, &1, limit: -@max_dom))
    think_sums(entries)
    socket = assign(socket, cache_us: cache_track(socket.assigns.cache_us, entries))
    top = entries |> Enum.map(&g(&1, :ord)) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> socket.assigns.top end)
    top = if socket.assigns.top && top && socket.assigns.top > top, do: socket.assigns.top, else: top
    # newest committed assistant message: once it lies past where the live draft began, the draft is a duplicate
    atop = for(e <- entries, to_string(g(e, :kind)) == "assistant_text", o = g(e, :ord), is_number(o), do: o) |> Enum.max(fn -> nil end)
    atop = Enum.max([atop, socket.assigns[:atop]] |> Enum.reject(&is_nil/1), fn -> nil end)

    socket
    |> assign(empty: socket.assigns.empty and entries == [], top: top, atop: atop)
    |> then(fn s -> if first?, do: assign(s, cursor: g(page, :cursor), more: g(page, :cursor) != nil), else: s end)
    |> clear_pending(entries)
    |> then(fn s -> if first?, do: assign(s, card_lo: card_lo(entries, g(page, :cursor))), else: s end)
  end

  # A tool call and its result are one row (keyed by call id, like the Python hub): the call carries
  # its result (`_res`), the result entry stays in the stream as a hidden placeholder. A result whose
  # call arrived in an earlier batch re-inserts that call (same dom id, updates in place).
  # B87: a pair the page window cuts in two stays one row: `ext_results` (results stored after the page) attach
  # to their calls, a result whose call lies before the page (`ext_calls`) is hidden until that page loads.
  defp pair(entries, socket, page) do
    cid = fn e -> g(g(g(e, :body) || %{}, :tool) || %{}, :call_id) end
    kind = fn e -> to_string(g(e, :kind)) end
    ext = g(page, :ext_results) || %{}
    results = for e <- entries, kind.(e) == "tool_result", c = cid.(e), into: ext, do: {c, e}
    known = socket.assigns[:calls] || %{}
    in_batch = for e <- entries, kind.(e) == "tool_call", c = cid.(e), into: MapSet.new(), do: c
    before = MapSet.new(g(page, :ext_calls) || [])

    paired =
      Enum.flat_map(entries, fn e ->
        c = cid.(e)

        case kind.(e) do
          "tool_call" ->
            e = job_of(e, socket.assigns[:wmap] || %{})
            [if(r = results[c], do: Map.put(e, :_res, r), else: e)]

          "tool_result" ->
            cond do
              MapSet.member?(in_batch, c) -> [Map.put(e, :_folded, true)]
              call = known[c] -> [Map.put(call, :_res, e), Map.put(e, :_folded, true)]
              MapSet.member?(before, c) -> [Map.put(e, :_folded, true)]
              true -> [e]
            end

          _ ->
            [e]
        end
      end)

    calls =
      Enum.reduce(entries, known, fn e, acc ->
        if kind.(e) == "tool_call" and cid.(e), do: Map.put(acc, cid.(e), e), else: acc
      end)

    calls = if map_size(calls) > 400, do: Map.new(Enum.take(Enum.sort_by(calls, fn {_, e} -> g(e, :ord) || 0 end, :desc), 200)), else: calls
    {paired, assign(socket, calls: calls)}
  end

  # hub_watch call -> the job it started (TS hub-side "Job NAME started" line under the call).
  defp job_of(e, wmap) when map_size(wmap) > 0 do
    tool = g(g(e, :body) || %{}, :tool) || %{}
    args = g(tool, :args)
    name = is_map(args) && (g(args, :name) || g(args, :id))

    if to_string(g(tool, :name)) == "hub_watch" and name && wmap[to_string(name)],
      do: Map.put(e, :_job, wmap[to_string(name)]),
      else: e
  end

  defp job_of(e, _), do: e

  # snapshot asks; a root page needs the topic-wide ask table (Timeline.load), so it reads it here
  defp apply_asks(socket, res) do
    cond do
      truthy(g(socket.assigns.node, :is_root)) and connected?(socket) and snap_on?() ->
        send(self(), {:root_asks, socket.assigns.nid})   # topic-wide asks + cards: right after the first paint
        socket

      truthy(g(socket.assigns.node, :is_root)) and connected?(socket) -> load_asks(socket)
      truthy(g(socket.assigns.node, :is_root)) -> socket
      match?({:ok, l} when is_list(l), res) -> socket |> assign(asks: elem(res, 1)) |> post_cards()
      true -> post_cards(socket)
    end
  end

  # the mount painted memo'd (possibly stale) cards; re-read them off the LiveView process after paint
  defp post_cards(socket) do
    if connected?(socket) do
      {nid, tid} = {socket.assigns.nid, topic_id(socket.assigns.node)}
      start_async(socket, :post_cards, fn -> {nid, PoliankaWeb.Read.Timeline.cards(nid, tid, false)} end)
    else
      socket
    end
  end

  defp load_asks(socket) do
    root = truthy(g(socket.assigns.node, :is_root))

    case PoliankaWeb.Read.Timeline.load(socket.assigns.nid, topic_id(socket.assigns.node), root) do
      {:ok, %{open: open, decided: decided}} -> assign(socket, asks: open, decided: decided)
      :error -> socket
    end
    |> load_cards(root)
  end

  # new or changed inline cards: same dom id updates in place, a new one lands at the bottom (it is the newest).
  # Cards older than the loaded transcript window stay out (they come in with "load older"), except open asks:
  # those must stay answerable, so an old open ask is shown at the bottom.
  defp load_cards(socket, root),
    do: merge_cards(socket, PoliankaWeb.Read.Timeline.cards(socket.assigns.nid, topic_id(socket.assigns.node), root))

  defp merge_cards(socket, cards) do
    old = MapSet.new(socket.assigns.cards)
    lo = socket.assigns.card_lo

    socket =
      cards
      |> Enum.reject(&MapSet.member?(old, &1))
      |> Enum.filter(&card_in_window?(&1, lo))
      |> Enum.reduce(socket, &stream_insert(&2, :entries, &1))

    # only the window is kept on the socket (see window_cards/2)
    assign(socket, cards: Enum.filter(cards, &card_in_window?(&1, lo)))
  end

  defp card_in_window?(_c, :unloaded), do: false
  defp card_in_window?(c, lo), do: PoliankaWeb.Read.Timeline.tkey(c.ts) >= lo or open_card?(c)

  defp open_card?(c), do: c._card == :ask and PoliankaWeb.Read.Timeline.status(c.row) == "open"

  # oldest loaded time: cards before it are not on the page (0 when the whole transcript is loaded)
  def card_lo(entries, cursor) do
    ts = for e <- entries, g(e, :kind) != "card", t = g(g(e, :body) || %{}, :ts) || g(e, :ts), do: PoliankaWeb.Read.Timeline.tkey(t)
    if cursor == nil or ts == [], do: 0, else: Enum.min(ts)
  end

  defp clear_pending(socket, entries) do
    users = for e <- entries, to_string(g(e, :kind)) == "user", do: {g(e, :idem), String.trim(to_string(g(e, :text) || g(g(e, :body), :text))), entry_ms(e)}
    pend = socket.assigns[:pending] || []

    {gone, pending} =
      Enum.split_with(pend, fn p ->
        Enum.any?(users, fn {idem, text, ms} -> idem == p.idem or pend_landed?(p, text, ms) end)
      end)

    adopted = Map.values(socket.assigns[:pend_alias] || %{})
    socket =
      gone
      |> Enum.reject(&(pend_dom(&1.idem) in adopted))
      |> Enum.reduce(assign(socket, pending: pending), &stream_delete_by_dom_id(&2, :entries, pend_dom(&1.idem)))
    if gone != [], do: push_event(socket, "pend_done", %{nid: socket.assigns.nid, idems: Enum.map(gone, & &1.idem)}), else: socket
  end

  # Seamless pending -> delivered: the pending bubble is a stream row ("e-pend-<idem>"); the user row
  # that confirms it takes over that DOM id, so LiveView patches the same node in place (only the
  # status mark changes: "sending…" -> the time) instead of removing one bubble and adding another.
  # The alias (real row dom id -> pending dom id) keeps later re-inserts of that row on the same node.
  # Only a row new to the page is adopted, and only by a send made from this page (it has :at): a row
  # already shown (a refresh re-reads the last page) or a bubble restored from the browser after a reload
  # would move an old message onto the bottom bubble, so it showed twice, out of order. Those bubbles are
  # just cleared (clear_pending) and the row stays where it is.
  defp adopt_pending(entries, socket, before) do
    pend = socket.assigns[:pending] || []
    alias0 = socket.assigns[:pend_alias] || %{}

    # a bubble keeps its place only while it is still the newest row: rows shown after it (the agent kept
    # working before it took the steer in) or landing in this batch ahead of the user row put the stored
    # position below them, so the bubble is dropped and the row shows where it is stored
    vis0 = socket.assigns[:vis_n] || 0
    vis1 = vis0 + Enum.count(entries, &new_row?(&1, before))
    socket = assign(socket, vis_n: vis1)

    {out, {alias1, _used, extra, _tail}} =
      Enum.map_reduce(entries, {alias0, MapSet.new(), [], false}, fn e, {al, used, extra, tail} ->
        nat = entry_dom_id(e)
        kind = to_string(g(e, :kind))
        tail2 = tail or new_row?(e, before)
        cond do
          kind != "user" -> {e, {al, used, extra, tail2}}
          d = al[nat] -> {Map.put(e, :_dom, d), {al, used, extra, tail}}
          MapSet.member?(before, entry_key(e)) -> {e, {al, used, extra, tail}}
          true ->
            text = String.trim(to_string(g(e, :text) || g(g(e, :body) || %{}, :text)))
            ms = entry_ms(e)

            hits =
              Enum.filter(pend, fn p ->
                is_integer(p[:at]) and not tail and vis0 <= (p[:vis_n] || 0) and not MapSet.member?(used, p.idem) and
                  (g(e, :idem) == p.idem or pend_landed?(p, text, ms))
              end)

            case hits do
              [] -> {e, {al, used, extra, tail}}
              [h | rest] ->
                # jcode joins messages queued while busy into one row: the first bubble becomes it, the rest go
                used = Enum.reduce(hits, used, &MapSet.put(&2, &1.idem))
                {Map.put(e, :_dom, pend_dom(h.idem)), {Map.put(al, nat, pend_dom(h.idem)), used, extra ++ Enum.map(rest, &pend_dom(&1.idem)), tail}}
            end
        end
      end)

    socket = Enum.reduce(extra, assign(socket, pend_alias: alias1), &stream_delete_by_dom_id(&2, :entries, &1))
    {out, socket}
  end

  # a row new to the page that shows below an earlier bubble (a tool result only closes its call row above)
  defp new_row?(e, before), do: to_string(g(e, :kind)) not in ["user", "tool_result"] and not MapSet.member?(before, entry_key(e))

  defp pend_dom(idem), do: "e-pend-" <> String.replace(to_string(idem), ~r/[^A-Za-z0-9_-]/, "_")

  defp pend_row(p), do: %{entry_id: "pend-" <> to_string(p.idem), _dom: pend_dom(p.idem), kind: "pend", text: p[:text] || "", idem: p.idem, state: pend_state(p), mode: p[:mode]}

  # 87: a send runs through here; pending bubbles carry a state (:sending, :failed, :unconfirmed) and the
  # failed/unconfirmed ones get Resend (same idem key, so a send that did land is not duplicated)
  defp do_send(socket, text, idem, mode, p) do
    sent =
      if PoliankaWeb.Uploads.any?(p),
        do: PoliankaWeb.Uploads.send(socket.assigns.nid, text, p, mode: mode, idem: idem),
        else: Data.act(:send, [socket.assigns.nid, text, [mode: mode, idem: idem]])

    case sent do
      {:ok, cid} ->
        if connected?(socket), do: Process.send_after(self(), {:pend_check, socket.assigns.nid, idem}, pend_ms())
        {:ok, put_pending(socket, %{idem: idem, cid: (is_binary(cid) && cid) || nil, text: text, mode: mode, state: :sending, at: System.system_time(:millisecond)})}
      {:error, r} -> {:error, r, socket}
    end
  end

  @doc false
  # a sent message landed when a user row has its text: the same text, or (sent from this page, a row
  # written after the send) a row that contains it, because jcode joins messages queued while it was busy
  # (and hub notices) into one user row. Without this the bubble stayed beside the real row (doubled)
  # and turned "unconfirmed" after 30 s (looked like a failed send).
  def pend_landed?(p, text, ms) do
    # rows carry Lili's "[Lili · <date> <time>Z]" header (Session.Server.lili_mark): compare without it
    text = String.trim(String.replace(to_string(text), ~r/\A\[Lili · [^\]]*\]\s*/u, ""))
    pt = String.trim(to_string(p[:text] || ""))
    # a row written before this send is an earlier message with the same text ("hello" twice), never this one
    # a bubble restored from the browser has no :at (it was not sent from this page) but keeps the send time
    # as :sent_at: it bounds "written before this send" the same way
    at = if is_integer(p[:at]), do: p[:at], else: p[:sent_at]
    recent = not (is_integer(at) and is_integer(ms)) or ms >= at - 10_000
    cond do
      pt == "" or not recent -> false
      text == pt -> true
      is_integer(p[:at]) and is_integer(ms) -> String.contains?(text, pt)
      # a restored bubble whose message jcode joined with others into one row: only a text long enough not to
      # match any later row by accident
      is_integer(p[:sent_at]) and is_integer(ms) and String.length(pt) >= 8 -> String.contains?(text, pt)
      true -> false
    end
  end

  defp entry_ms(e) do
    case g(e, :ts) || g(e, :at) do
      t when is_binary(t) -> case DateTime.from_iso8601(t) do {:ok, d, _} -> DateTime.to_unix(d, :millisecond); _ -> nil end
      t when is_integer(t) -> t
      _ -> nil
    end
  end

  defp put_pending(socket, item) do
    pend = socket.assigns[:pending] || []

    pend =
      if Enum.any?(pend, &(&1.idem == item.idem)),
        do: Enum.map(pend, &if(&1.idem == item.idem, do: Map.merge(&1, item), else: &1)),
        else: pend ++ [Map.put_new(item, :vis_n, socket.assigns[:vis_n] || 0)]

    socket = assign(socket, pending: pend)
    case Enum.find(pend, &(&1.idem == item.idem)) do
      %{text: t} = p when is_binary(t) and t != "" -> stream_insert(socket, :entries, pend_row(p), limit: -@max_dom)
      _ -> socket
    end
  end

  @doc false
  # flag :message_status on: the projected state is the only source; a message without a row yet reads sending
  def cmd_state(%{assigns: %{msg_status: %{} = ms}}, %{cid: cid}) when is_binary(cid) and is_map_key(ms, cid),
    do: Polianka.Bubble.status(Map.fetch!(ms, cid))

  def cmd_state(%{assigns: %{msg_status: %{}}}, _it), do: :sending

  @doc false
  # the bubble's state from its hub command (matched by cid or idem key): what a reload or a late
  # check shows. nil = no command found (the send never reached the hub)
  def cmd_state(socket, it) do
    c = Enum.find(socket.assigns[:cmds] || [], &((it[:cid] && &1["id"] == it[:cid]) || &1["idem_key"] == it.idem))
    case c do
      nil -> nil
      %{"status" => s} when s in ["failed", "expired", "rejected"] -> :failed
      %{"delivered" => %{"how" => "failed"}} -> :failed
      %{"delivered" => %{"how" => "restarting"}} -> if cmd_stale?(c), do: :delivered, else: :restarting
      %{"delivered" => %{"how" => "starting"}} -> if cmd_stale?(c), do: :delivered, else: :starting
      %{"delivered" => %{"how" => "queued"}} -> if cmd_stale?(c), do: :delivered, else: :queued
      %{"delivered" => %{}} -> :delivered
      # the edge accepted it (ok) and jcode has not injected it yet: it waits in the session's queue, never lost
      %{"status" => "ok"} -> if cmd_stale?(c), do: :delivered, else: :queued
      %{"queued" => true} -> if cmd_stale?(c), do: :delivered, else: :queued
      %{"data" => %{"queued" => true}} -> if cmd_stale?(c), do: :delivered, else: :queued
      _ -> :sending
    end
  end

  # A steer waits only for the running tool call to end, so an accepted command that still reads "queued"
  # long after it was sent was injected and answered long ago. The hub records no later "injected" mark
  # (and lost the mark on a restart before it was persisted), so the bubble derives the state from the age.
  @cmd_stale_ms 600_000
  defp cmd_stale?(c) do
    case DateTime.from_iso8601(to_string(c["sent_at"] || c["created_at"] || "")) do
      {:ok, d, _} -> System.os_time(:millisecond) - DateTime.to_unix(d, :millisecond) > @cmd_stale_ms
      _ -> false
    end
  end

  defp pend_ms, do: Polianka.Config.get(:pend_confirm_ms)

  defp pend_state(p), do: Map.get(p, :state, :sending)

  @impl true
  def handle_event("load_older", _p, %{assigns: %{cursor: nil}} = socket), do: {:noreply, socket}
  def handle_event("load_older", _p, %{assigns: %{older_n: n}} = socket) when n >= @max_dom, do: {:noreply, socket}

  def handle_event("load_older", _p, socket) do
    case Data.read(:transcript, [socket.assigns.nid, [before: socket.assigns.cursor, limit: @page]]) do
      {:ok, page} ->
        entries = g(page, :entries) || []
        entries = PoliankaWeb.Read.Timeline.merge(entries, all_cards(socket), complete: g(page, :cursor) == nil, newest: false)
        {paired, socket} = pair(entries, shown(socket, entries), page)
        socket = paired |> Enum.reverse() |> Enum.reduce(socket, &stream_insert(&2, :entries, &1, at: 0))
        think_sums(entries)
        socket = assign(socket, cache_us: cache_track(socket.assigns.cache_us, entries))
        lo = card_lo(entries, g(page, :cursor))
        lo = if is_number(socket.assigns.card_lo) and is_number(lo), do: min(lo, socket.assigns.card_lo), else: lo
        # robustness 14: older pages stop once @max_dom entries were added, so the DOM stays bounded
        n = (socket.assigns[:older_n] || 0) + length(paired)
        more = g(page, :cursor) != nil and n < @max_dom
        {:noreply, assign(socket, cursor: g(page, :cursor), more: more, empty: false, card_lo: lo, older_n: n)}

      {:error, _} ->
        {:noreply, err(socket, "Couldn't load earlier messages, try again.")}
    end
  end

  def handle_event("send", p, socket) do
    text = to_string(p["text"] || "")
    idem = present(p["idem"]) || "web-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    mode = case p["as"] do "steer" -> :steer; "follow_up" -> :follow_up; _ -> :send end

    cond do
      String.trim(text) == "" and not PoliankaWeb.Uploads.any?(p) ->
        {:noreply, err(socket, "Nothing to send: type a message or attach a file.")}

      Enum.any?(socket.assigns[:pending] || [], &(&1.idem == idem and pend_state(&1) in [:sending, :delivered, :queued, :restarting, :starting])) ->
        {:noreply, push_event(socket, "sent", %{nid: socket.assigns.nid, idem: idem})}

      true ->
        case do_send(socket, text, idem, mode, p) do
          {:ok, socket} ->
            {:noreply, socket |> assign(send_error: nil) |> push_event("sent", %{nid: socket.assigns.nid, idem: idem})}

          {:error, :empty_message, socket} ->
            {:noreply, socket |> err("Nothing to send: the attachment isn't uploaded yet, wait for the ✓ and try again.") |> push_event("send_failed", %{nid: socket.assigns.nid, idem: idem})}

          {:error, reason, socket} ->
            {:noreply, socket |> err("Not sent (#{fmt(reason)}): your draft is kept, try again.") |> push_event("send_failed", %{nid: socket.assigns.nid, idem: idem})}
        end
    end
  end

  # 87: Resend a failed / unconfirmed bubble with its own idem key
  def handle_event("cmd_resend", %{"cid" => cid}, socket) do
    case Enum.find(socket.assigns[:cmds] || [], &(&1["id"] == cid)) do
      %{"topic" => tid} ->
        case Data.act(:resend_command, [cid, [topic: tid]]) do
          {:ok, _} -> {:noreply, socket |> assign(send_error: nil) |> load_cmds()}
          _ -> {:noreply, err(socket, "Couldn't resend the command, try again.")}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("resend", %{"idem" => idem}, socket) do
    case Enum.find(socket.assigns[:pending] || [], &(&1.idem == idem)) do
      nil ->
        {:noreply, socket}

      it ->
        case do_send(socket, it.text, idem, Map.get(it, :mode, :send), %{}) do
          {:ok, socket} -> {:noreply, assign(socket, send_error: nil)}
          {:error, r, socket} -> {:noreply, socket |> put_pending(%{idem: idem, state: :failed}) |> err("Not sent (#{fmt(r)}).")}
        end
    end
  end

  def handle_event("discard_pending", %{"idem" => idem}, socket) do
    pend = Enum.reject(socket.assigns[:pending] || [], &(&1.idem == idem))
    {:noreply, socket |> assign(pending: pend) |> stream_delete_by_dom_id(:entries, pend_dom(idem)) |> push_event("pend_done", %{nid: socket.assigns.nid, idems: [idem]})}
  end

  # 87 / 130: after a reload or reconnect the browser hands back what it sent but never saw in the
  # transcript; those already in show up as done, the rest come back as unconfirmed bubbles with Resend
  def handle_event("restore_pending", %{"items" => items}, socket) when is_list(items) do
    items =
      for %{"idem" => i, "text" => t} = it <- Enum.take(items, 20), is_binary(i) and is_binary(t) and t != "",
          not Enum.any?(socket.assigns[:pending] || [], &(&1.idem == i)),
          do: %{idem: i, text: t, mode: if(it["mode"] == "follow_up", do: :follow_up, else: :send), state: :unconfirmed, sent_at: if(is_integer(it["at"]), do: it["at"])}

    # drop those already in the transcript first, then show the rest (no insert + delete in one diff)
    socket = assign(socket, pending: (socket.assigns[:pending] || []) ++ items)

    socket =
      case items != [] && Data.read(:transcript, [socket.assigns.nid, [before: nil, limit: @page]]) do
        {:ok, page} -> clear_pending(socket, g(page, :entries) || [])
        _ -> socket
      end

    left = MapSet.new(socket.assigns.pending, & &1.idem)
    socket = if items != [], do: load_cmds(socket), else: socket
    items = Enum.filter(items, &MapSet.member?(left, &1.idem))
    # the hub delivered it: the session has it and its row comes with the transcript, where it belongs;
    # a bubble at the bottom would only repeat an old message (also when the transcript read timed out)
    {done, items} = Enum.split_with(items, &(cmd_state(socket, &1) == :delivered))
    done_ids = MapSet.new(done, & &1.idem)
    socket = assign(socket, pending: Enum.reject(socket.assigns.pending, &MapSet.member?(done_ids, &1.idem)))
    socket = if done != [], do: push_event(socket, "pend_done", %{nid: socket.assigns.nid, idems: Enum.map(done, & &1.idem)}), else: socket
    socket =
      items
      |> Enum.reduce(socket, fn it, s ->
        c = Enum.find(s.assigns[:cmds] || [], &(&1["idem_key"] == it.idem))
        it = Map.merge(it, %{cid: c && c["id"], state: cmd_state(s, it) || :unconfirmed})
        if connected?(s) and it.state != :unconfirmed, do: Process.send_after(self(), {:pend_check, s.assigns.nid, it.idem}, 5_000)
        put_pending(s, it)
      end)
    {:noreply, socket}
  end

  def handle_event("restore_pending", _p, socket), do: {:noreply, socket}

  # the queued-message chip's Edit: drop the session's queue and put its text back in the box
  def handle_event("edit_queued", _p, socket) do
    case queued(socket.assigns[:pending]) do
      [] -> {:noreply, socket}
      q ->
        case Data.act(:clear_queue, [socket.assigns.nid]) do
          {:ok, _} ->
            idems = Enum.map(q, & &1.idem)
            socket = Enum.reduce(idems, socket, &stream_delete_by_dom_id(&2, :entries, pend_dom(&1)))
            {:noreply,
             socket
             |> assign(pending: Enum.reject(socket.assigns.pending, &(&1.idem in idems)))
             |> push_event("pend_done", %{nid: socket.assigns.nid, idems: idems})
             |> push_event("edit_draft", %{nid: socket.assigns.nid, text: Enum.map_join(q, "\n\n", & &1.text)})}
          {:error, r} -> {:noreply, err(socket, "Could not take the queued message back (#{fmt(r)}).")}
        end
    end
  end

  def handle_event("abort", _p, socket) do
    case Data.act(:abort, [socket.assigns.nid]) do
      {:ok, _} -> {:noreply, socket}
      {:error, r} -> {:noreply, err(socket, "Stop failed (#{fmt(r)}).")}
    end
  end

  # "✔ Mark complete…" on a done report card in the chat (ReportLive.Components.repline / repalert)
  def handle_event("complete", %{"node" => node}, socket) when is_binary(node) and node != "" do
    case Data.act(:complete, [node, []]) do
      {:error, r} -> {:noreply, err(socket, "Not marked complete (#{fmt(r)}).")}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("answer", %{"ask" => aid, "answer" => ans} = p, socket) do
    ans = String.trim(ans)

    if ans == "" do
      {:noreply, socket}
    else
      idem = "ask:" <> aid <> ":" <> Base.url_encode64(:crypto.hash(:sha256, ans), padding: false)

      node = present(p["node"]) || socket.assigns.nid
      opts = [idem: idem, node: node] ++ List.wrap(if t = present(p["topic"]) || topic_id(socket.assigns.node), do: {:topic, t})

      case Data.act(:answer_ask, [aid, ans, opts]) do
        {:ok, _} ->
          asks = Enum.map(socket.assigns.asks, &if(to_string(g(&1, :id)) == aid, do: Map.put(&1, :status, "answered"), else: &1))
          {:noreply, assign(socket, asks: asks)}

        {:error, r} ->
          {:noreply, err(socket, "Answer not sent (#{fmt(r)}).")}
      end
    end
  end

  # a several-question card: answers[qid][option | options[] | text]; blank questions are left out (skipped when the card allows)
  def handle_event("answer", %{"ask" => aid, "answers" => %{} = raw} = p, socket) do
    answers =
      for {qid, v} <- raw, v = clean_answer(v), into: %{}, do: {qid, v}

    idem = "ask:" <> aid <> ":" <> Base.url_encode64(:crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(answers))), padding: false)
    node = present(p["node"]) || socket.assigns.nid
    opts = [idem: idem, node: node] ++ List.wrap(if t = present(p["topic"]) || topic_id(socket.assigns.node), do: {:topic, t})

    case Data.act(:answer_ask, [aid, %{"answers" => answers}, opts]) do
      {:ok, _} ->
        asks = Enum.map(socket.assigns.asks, &if(to_string(g(&1, :id)) == aid, do: Map.put(&1, :status, "answered"), else: &1))
        {:noreply, assign(socket, asks: asks)}

      {:error, r} ->
        {:noreply, err(socket, "Answer not sent (#{fmt(r)}).")}
    end
  end

  def handle_event("topic_op", %{"op" => op}, socket) do
    a = Data.actions_mod()
    tid = topic_id(socket.assigns.node)

    res =
      case op do
        "pause_all" -> a.pause_all(tid)
        "resume_all" -> a.pause_all(tid, resume: true)
        "stop_all" -> a.stop_all(tid)
        "hold" -> a.hold(tid)
      end

    {:noreply, assign(socket, send_error: match?({:error, _}, res) && PoliankaWeb.Controls.Helpers.err_text(elem(res, 1)))}
  end

  # Lili's own click (the page is behind her login): same human grant as Topic Settings, scope = any action
  def handle_event("unsup_grant", %{"when" => w}, socket) when w in ["24h", "7d", "topic"] do
    tid = topic_id(socket.assigns.node)

    case Data.act(:allow_all_actions, [tid, w, [idem: "unsup-" <> Integer.to_string(System.unique_integer([:positive]))]]) do
      {:error, r} -> {:noreply, err(socket, "Grant not created (#{fmt(r)}).")}
      _ -> {:noreply, assign(socket, send_error: nil) |> put_flash(:info, "Manager may run actions without asking (#{w}).")}
    end
  end

  # ⋯ sends open=1; the sheet's Close / Esc send no value (closes). Explicit state, so a client-side close never desyncs it.
  # the job list dialog (opened from the ⧗ chip by jobs.js) is LiveView-rendered here, so job events and the tick refresh it
  def handle_event("jobs_open", _p, socket), do: {:noreply, socket |> assign(:jobs_dlg, %{}) |> refresh_jobs()}
  def handle_event("jobs_close", _p, socket), do: {:noreply, assign(socket, :jobs_dlg, nil)}

  def handle_event("menu", p, socket), do: {:noreply, assign(socket, menu_open: p["open"] in ["1", true])}
  def handle_event("dismiss_error", _p, socket), do: {:noreply, assign(socket, send_error: nil)}

  # the composer banner sits under the input, often off-screen: errors also raise a toast that stays until dismissed
  defp err(socket, msg), do: socket |> assign(send_error: msg) |> push_event("toast", %{kind: "err", text: msg})

  defp clean_answer(%{} = v) do
    opt = present(v["option"])
    opts = for o <- List.wrap(v["options"]), present(o), do: o
    text = present(v["text"])
    m = %{"option" => opt, "options" => (if opts == [], do: nil, else: opts), "text" => text} |> Map.reject(fn {_, x} -> is_nil(x) end)
    if m == %{}, do: nil, else: m
  end

  defp clean_answer(_), do: nil

  @impl true
  def handle_info({:events, evs}, socket), do: {:noreply, on_events(socket, evs)}
  def handle_info(:ev_flush, socket), do: {:noreply, ev_flush(socket)}
  def handle_info({:topic_events, _tid, evs}, socket), do: {:noreply, on_events(socket, evs)}

  # live text arrives coalesced on "live:<nid>" (LiveText); the raw sources ({:stream, nid, ev} on "node:",
  # {:ext_stream, ...} on "stream:<tid>", which a page from before a hot load may still get) are LiveText's.
  def handle_info({:live, nid, :chunk, t}, socket) when is_binary(t), do: {:noreply, if(nid == socket.assigns.nid, do: live_add(socket, t), else: socket)}
  def handle_info({:live, nid, :chunk, o, t}, socket) when is_binary(t) and is_integer(o),
    do: {:noreply, if(nid == socket.assigns.nid, do: live_chunk(socket, o, t), else: socket)}
  def handle_info({:live, nid, :reset}, socket), do: {:noreply, if(nid == socket.assigns.nid, do: live_clear(socket), else: socket)}
  def handle_info({:live, nid, :done}, socket), do: {:noreply, if(nid == socket.assigns.nid, do: live_done(socket), else: socket)}
  def handle_info({:live_wait, nid, n}, socket), do: {:noreply, if(nid == socket.assigns.nid, do: live_wait(socket, n), else: socket)}
  def handle_info({:pend_check, nid, idem}, socket) do
    if nid == socket.assigns.nid and Enum.any?(socket.assigns[:pending] || [], &(&1.idem == idem and pend_state(&1) in [:sending, :queued, :delivered, :restarting, :starting])) do
      socket = socket |> load_latest() |> load_cmds()
      case Enum.find(socket.assigns.pending, &(&1.idem == idem)) do
        nil -> {:noreply, socket}
        it ->
        st = cmd_state(socket, it) || :unconfirmed
        # still on its way (target restarting, queued behind a turn): keep checking so the bubble converges
        if st in [:sending, :queued, :delivered, :restarting, :starting], do: Process.send_after(self(), {:pend_check, nid, idem}, min(pend_ms(), 5_000))
        {:noreply, put_pending(socket, %{idem: idem, state: st})}
      end
    else
      {:noreply, socket}
    end
  end

  # a thinking block's one-line summary landed (ThinkSum): the page swaps it into the row's summary
  def handle_info({:think_sum, key, line}, socket), do: {:noreply, push_event(socket, "think_sum", %{key: key, line: line})}

  def handle_info({:live_tick, nid}, socket), do: {:noreply, if(nid == socket.assigns.nid, do: live_tick(socket), else: socket)}
  # legacy shape without a node id: only this page's own Session.Server sends it
  def handle_info({:stream, %{} = ev}, socket), do: {:noreply, on_stream(socket, ev)}
  def handle_info({:stream, _nid, %{}}, socket), do: {:noreply, socket}
  def handle_info({:ext_stream, _, _}, socket), do: {:noreply, socket}

  # row 68: the session is gone; back to its topic
  def handle_info({:control_done, :delete_session, _nid}, socket) do
    n = socket.assigns[:node] || %{}
    tid = (is_map(n) && (n["topic"] || n[:topic])) || nil
    {:noreply, push_navigate(socket, to: if(is_binary(tid), do: "/t/#{tid}", else: "/"))}
  end

  def handle_info({:control_done, _op, _nid}, socket), do: {:noreply, socket |> assign(menu_open: false) |> refresh_node()}
  def handle_info({:late, nid, d}, %{assigns: %{nid: nid, node: node}} = socket) when not is_nil(node),
    do: {:noreply, assign(socket, Map.delete(head_info(node, nid, d), :topic_online))}

  def handle_info({:late, _, _}, socket), do: {:noreply, socket}

  # the header's job count follows job events (sub-agents, bg tasks, watches) and a slow tick for age-based states
  def handle_info(:jobs_refresh, socket), do: {:noreply, socket |> assign(:jobs_pending, false) |> refresh_jobs()}
  def handle_info(:jobs_tick, socket) do
    Process.send_after(self(), :jobs_tick, @jobs_tick_ms)
    {:noreply, refresh_jobs(socket)}
  end

  def handle_info({:root_asks, nid}, %{assigns: %{nid: nid, node: node}} = socket) when not is_nil(node),
    do: {:noreply, load_asks(socket)}

  def handle_info({:root_asks, _}, socket), do: {:noreply, socket}

  def handle_info(:mark_seen, socket) do
    PoliankaWeb.Unread.mark(socket.assigns.nid)

    case Data.read(:mark_seen, [socket.assigns.nid]) do
      {:ok, %{"prev" => prev, "seen" => now}} -> {:noreply, assign(socket, seen_prev: prev, seen_now: now)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info(:load_cmds, socket), do: {:noreply, load_cmds(socket)}
  def handle_info(:resync, socket), do: {:noreply, if(socket.assigns.node, do: resync(socket), else: socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @doc false
  def on_stream(socket, ev) do
    case g(ev, :ev) || g(ev, :kind) do
      "text_delta" -> live_add(socket, to_string(g(ev, :text) || ""))
      k when k in ["text_done", "turn_done", "turn_stopped", "turn_failed", "end", "done", :end, :done] -> live_done(socket)
      _ -> socket
    end
  end

  # ---- live text (74, H3, H29, robustness 8). Chunks are a LiveView stream, so each flush sends only the
  # appended text. `live`: nil | :on | :done. A finished message stays until a newer transcript entry
  # has landed (no vanish/reappear), at most ~4 s. `live_stalled`: no text for @stall_ms while streaming.
  @stall_ms 20_000
  @wait_ms 400
  @wait_max 10

  @doc false
  def live_add(socket, ""), do: socket

  def live_add(socket, t) do
    socket = if socket.assigns[:live] == :done, do: live_clear(socket), else: ensure_live(socket)
    # where this draft began: a committed assistant entry past it replaces the draft (no double message)
    socket = if socket.assigns[:live] != :on, do: assign(socket, live_top: socket.assigns[:top]), else: socket
    seq = System.unique_integer([:positive, :monotonic])
    if socket.assigns[:live] != :on and connected?(socket), do: Process.send_after(self(), {:live_tick, socket.assigns.nid}, 5_000)

    socket
    |> stream_insert(:live, %{id: "lc#{seq}", t: t})
    |> assign(live: :on, live_ms: System.monotonic_time(:millisecond), live_stalled: false, partial: nil,
      live_len: (socket.assigns[:live_len] || 0) + byte_size(t))
  end

  # a chunk at byte offset `o` of the current message: drop the part a replay already showed (no doubled text)
  defp live_chunk(socket, o, t) do
    have = if socket.assigns[:live] == :on, do: socket.assigns[:live_len] || 0, else: 0
    skip = have - o

    cond do
      skip <= 0 -> live_add(socket, t)
      skip >= byte_size(t) -> socket
      true -> live_add(socket, binary_part(t, skip, byte_size(t) - skip))
    end
  end

  @doc false
  def live_clear(socket) do
    socket
    |> ensure_live()
    |> stream(:live, [], reset: true)
    |> assign(live: nil, live_stalled: false, live_top: nil, partial: nil, live_len: 0)
  end

  defp live_done(socket) do
    if socket.assigns[:live] == :on do
      socket = socket |> assign(live: :done, live_stalled: false) |> load_latest()
      live_settle(socket, 1)
    else
      # a second :done (text_done then turn/message_end) loads the committed entry: drop the draft with it
      socket |> load_latest() |> live_settle(@wait_max)
    end
  end

  defp live_wait(socket, n) do
    if socket.assigns[:live] == :done, do: socket |> load_latest() |> live_settle(n + 1), else: socket
  end

  # the committed entry is in (the newest ord moved past where it was when the message ended): drop the copy
  defp live_settle(socket, n) do
    top0 = socket.assigns[:live_top]
    atop = socket.assigns[:atop]

    cond do
      socket.assigns[:live] not in [:on, :done] -> socket
      atop != nil and (top0 == nil or atop > top0) -> live_clear(socket)
      socket.assigns[:live] == :on -> socket
      n > @wait_max -> live_clear(socket)
      true ->
        if connected?(socket), do: Process.send_after(self(), {:live_wait, socket.assigns.nid, n}, @wait_ms)
        socket
    end
  end

  defp live_tick(socket) do
    if socket.assigns[:live] == :on do
      Process.send_after(self(), {:live_tick, socket.assigns.nid}, 5_000)
      stalled = System.monotonic_time(:millisecond) - (socket.assigns[:live_ms] || 0) > stall_ms()
      if stalled != socket.assigns[:live_stalled], do: assign(socket, live_stalled: stalled), else: socket
    else
      socket
    end
  end

  defp stall_ms, do: (Polianka.Config.get(:live_stall_ms) || @stall_ms)

  # reconnect / open mid-turn: the text so far comes back in one chunk (H3, 130)
  defp live_replay(socket) do
    with true <- connected?(socket), {t, :on} <- LiveText.get(socket.assigns.nid) do
      socket |> live_clear() |> live_add(t)
    else
      _ -> socket
    end
  end

  # a page from before a hot load has no :live stream yet
  defp ensure_live(socket) do
    if Map.has_key?(socket.assigns[:streams] || %{}, :live), do: socket, else: stream(socket, :live, [])
  end

  defp on_events(socket, evs) do
    nid = socket.assigns.nid
    mine = Enum.filter(List.wrap(evs), fn e -> n = g(e, :node) || g(e, :nid); n == nil or to_string(n) == nid end)

    socket = if Enum.any?(List.wrap(evs), &job_event?/1), do: schedule_jobs(socket), else: socket
    socket = mark_delivered(socket, mine)
    # a turn that ends while this page is open was seen: keep the sidebar mark off
    if Enum.any?(mine, &(to_string(g(&1, :type) || "") == "turn.ended")), do: PoliankaWeb.Unread.mark(nid)

    cond do
      mine != [] -> own_refresh(socket, refresh_flags(mine))
      truthy(g(socket.assigns.node, :is_root)) and Enum.any?(List.wrap(evs), &PoliankaWeb.Read.Timeline.card_event?/1) -> load_asks(socket)
      true -> socket
    end
  end

  # Own events come in bursts (a turn emits dozens). The first one refreshes at once; the rest of the
  # burst is coalesced into one trailing refresh per ev_ms() (app env :session_ev_ms, 0 disables). The asks/cards read (several table copies)
  # only runs when the burst had an event that can change them.
  defp ev_ms, do: Polianka.Config.get(:session_ev_ms)

  defp own_refresh(socket, fl) do
    cond do
      ev_ms() == 0 -> do_own_refresh(socket, fl)
      socket.assigns[:ev_timer] -> own_refresh_due(socket, fl)
      true -> own_refresh_now(socket, fl)
    end
  end

  defp own_refresh_due(socket, fl), do: assign(socket, ev_due: true, ev_fl: merge_flags(socket.assigns[:ev_fl], fl))

  defp own_refresh_now(socket, fl) do
    if connected?(socket), do: Process.send_after(self(), :ev_flush, ev_ms())
    socket |> assign(ev_timer: connected?(socket), ev_due: false, ev_fl: nil) |> do_own_refresh(fl)
  end

  defp do_own_refresh(socket, fl) do
    socket = if fl.node, do: refresh_node(socket), else: socket
    socket = if fl.tx, do: load_latest(socket), else: socket
    socket = if fl.asks, do: load_asks(socket), else: socket
    live_settle(socket, 0)
  end

  defp ev_flush(socket) do
    if socket.assigns[:ev_due] do
      Process.send_after(self(), :ev_flush, ev_ms())
      fl = socket.assigns[:ev_fl] || refresh_flags([%{}])
      socket |> assign(ev_due: false, ev_fl: nil) |> do_own_refresh(fl)
    else
      assign(socket, ev_timer: false)
    end
  end

  defp merge_flags(nil, fl), do: fl
  defp merge_flags(a, b), do: %{node: a.node or b.node, tx: a.tx or b.tx, asks: a.asks or b.asks}

  # What a burst of own events can change. Event type table:
  #   presence.* autonomy.* mode.* watch.* job.*   -> nothing on this page's node/transcript/asks
  #                                                   (jobs badge has its own debounced path)
  #   session.* control.* input.* node.* studio.*  -> node row (status, model, access...)
  #   everything except the meta group above       -> transcript tail (entries, tool calls, text)
  #   untyped, ask.* claim.* post.* card.* result.* and Timeline.card_event? -> asks and cards
  @doc false
  def refresh_flags(evs) do
    ts = Enum.map(evs, &etype/1)
    meta = fn t -> t != "" and String.starts_with?(t, ["presence.", "autonomy.", "mode.", "watch.", "job."]) end
    %{
      asks: Enum.any?(evs, &asks_event?/1),
      tx: Enum.any?(ts, &(not meta.(&1))),
      node: Enum.any?(ts, &(&1 == "" or String.starts_with?(&1, ["session.", "control.", "input.", "node.", "studio.", "subagent."])))
    }
  end

  defp etype(e), do: to_string(g(e, :type) || g(e, :kind))

  # untyped events, cards and anything ask/claim/post/result shaped can change the asks and inline cards
  defp asks_event?(e) do
    t = to_string(g(e, :type) || g(e, :kind))
    t == "" or PoliankaWeb.Read.Timeline.card_event?(e) or String.starts_with?(t, ["ask.", "claim.", "post.", "card.", "result."])
  end

  # Lili's rule: "delivered" shows as soon as the session runtime has the message (input.delivered,
  # published when the command is applied: accepted, steered or queued), never waiting for the
  # turn to start or the model's first token. The bubble keeps its node; only the mark changes.
  defp mark_delivered(socket, evs) do
    hows =
      for e <- evs, to_string(g(e, :type)) == "input.delivered", p = g(e, :payload) || %{},
          c = g(p, :cmd) || g(p, :cmd_id), is_binary(c), into: %{}, do: {c, g(p, :how)}

    if hows == %{} do
      socket
    else
      (socket.assigns[:pending] || [])
      |> Enum.filter(&(Map.has_key?(hows, &1[:cid]) and pend_state(&1) in [:sending, :unconfirmed, :restarting, :starting, :queued, :delivered]))
      |> Enum.reduce(socket, &put_pending(&2, %{idem: &1.idem, state: case hows[&1.cid] do "queued" -> :queued; "restarting" -> :restarting; "starting" -> :starting; "failed" -> :failed; _ -> :delivered end}))
    end
  end

  defp refresh_node(socket) do
    case Data.read(:node, [socket.assigns.nid]) do
      {:ok, n} -> assign(socket, node: n)
      _ -> socket
    end
  end

  defp present(nil), do: nil
  defp present(""), do: nil
  defp present(s), do: s
  defp fmt(r) when is_binary(r), do: r
  defp fmt({:bad_arg, m}) when is_binary(m), do: m
  defp fmt({:broker, e}), do: "broker: " <> fmt(e)
  defp fmt(r) when is_atom(r), do: Atom.to_string(r) |> String.replace("_", " ")
  defp fmt(r), do: inspect(r)

  defp controls_mod(m), do: if(Code.ensure_loaded?(m), do: m)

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

  def render(assigns) do
    assigns =
      assign(assigns,
        s: assigns.node,
        tid: topic_id(assigns.node),
        tname: assigns[:tname] || topic_name(assigns.node),
        mp: controls_mod(PoliankaWeb.Controls.ModelPicker),
        sm: controls_mod(PoliankaWeb.Controls.SessionMenu),
        read: Data.read_mod(),
        actions: Data.actions_mod(),
        root: truthy(g(assigns.node, :is_root))
      )

    ~H"""
    <PoliankaWeb.Layouts.app
      mainclass={"sessmain#{if @root, do: " topicmain"}"}
      side={@side}
      cur_topic={@cur_topic || topic_id(@node)}
    >
      <:crumbs><a href={"/t/#{@tid}"}>{@tname}</a><span class="sep">›</span>{g(@s, :name)}</:crumbs>
      <.shead s={@s} nid={@nid} tid={@tid} tname={@tname} root={@root} online={assigns[:topic_online] != false} jobs={assigns[:jobs] || 0} jb={assigns[:jb]} has_report={assigns[:has_report] || false} jobs_dlg={assigns[:jobs_dlg]} dec={@asks} names={dec_names(@cards)} />
      <%!-- L3b slot: session menu (resume / kill / reopen / complete) --%>
      <.live_component :if={@sm && @menu_open} module={@sm} id="smenu" node={Map.merge(%{"topic" => @tid, "topic_name" => @tname}, Map.new(@s, fn {k, v} -> {to_string(k), v} end))} show={true}
        actions={@actions} notify={self()} on_close={Phoenix.LiveView.JS.push("menu")} />
      <div class={"session-grid#{if @root, do: " qgrid"}"} id={"sg-#{@nid}"} data-pane="chat">
        <div class={"tx#{if @root, do: " qchat"}"} data-transcript-node={@nid} data-root={@root && "1"}>
          <div :if={@root} class="hdr-ops row">
            <button class="btn sm ghost" phx-click="topic_op" phx-value-op="pause_all">⏸ Pause all</button>
            <button class="btn sm ghost" phx-click="topic_op" phx-value-op="resume_all">▶ Resume all</button>
            <button class="btn sm danger" phx-click="topic_op" phx-value-op="stop_all" data-confirm="Stop every working session?">■ Stop all</button>
            <button class="btn sm ghost" phx-click="topic_op" phx-value-op="hold">✋ Hold</button>
            <a class="btn sm ghost" id="topic-settings-link" href={"/t/#{@tid}/settings"}>⚙ Settings</a>
            <details class="unsup-menu" id="unsup-menu" phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])}>
              <summary class="btn sm ghost">🔑 Manager may run actions without asking ▾</summary>
              <div class="row">
                <button class="btn sm" id="unsup-hdr-24h" phx-click="unsup_grant" phx-value-when="24h">24 h</button>
                <button class="btn sm" id="unsup-hdr-7d" phx-click="unsup_grant" phx-value-when="7d">7 d</button>
                <button class="btn sm" id="unsup-hdr-topic" phx-click="unsup_grant" phx-value-when="topic">Until revoked</button>
                <a class="btn sm ghost" href={"/t/#{@tid}/settings#unsup"}>Status / Revoke</a>
              </div>
            </details>
          </div>
          <.task_card :if={assigns[:task]} t={@task} nid={@nid} node={@node} />
          <div :if={@more} class="tx-more" style="text-align:center">
            <button class="btn sm ghost" phx-click="load_older" data-load-older>Load earlier messages</button>
          </div>
          <div id={"transcript-#{@nid}"} aria-live="polite" phx-update="stream" phx-hook="TxStick">
            <.entry :for={{id, e} <- @streams.entries} id={id} e={e} q={@root} me={g(@node, :name)} nid={@nid} />
          </div>
          <.start_row s={@s} nid={@nid} />
          <%!-- dead render only: fold the step runs right after the transcript, before the first paint --%>
          <script :if={assigns[:dead]}><%= Phoenix.HTML.raw(PoliankaWeb.Layouts.stepfold_js()) %></script>
          <div :if={@empty and not @more} class="empty tx-empty" style="margin:var(--s4) 0">
            <div class="em-ico">💬</div><div class="em-title">No messages yet</div>
            <p>The conversation will appear here once the workstation sends it.</p>
          </div>
          <div id={"live-#{@nid}"} class={["partial", assigns[:live_stalled] && "stalled"]} hidden={is_nil(assigns[:live])} data-live={assigns[:live]}>
            <div class="entry assistant streaming" style="white-space:pre-wrap"><span id={"livec-#{@nid}"} phx-update="stream"><span :for={{id, c} <- (assigns[:streams][:live] || [])} id={id}>{c.t}</span></span></div>
            <p :if={assigns[:live_stalled]} class="tiny muted stall" role="status">⚠ No new text for a while: the stream may have stalled (it resumes or reloads on its own).</p>
          </div>
          <div id={"pending-#{@nid}"} class="pending" role="status" aria-live="polite"></div>
          <ul :if={open_cmds(@cmds) != []} id={"cmdq-#{@nid}"} class="cmdq tiny muted" aria-label="Command queue">
            <li :for={c <- open_cmds(@cmds)} id={"cmd-#{c["id"]}"} class={"cmd-#{c["status"]}"}>
              <span class="chip">{c["op"]}</span> <span>{c["status"]}</span>
            </li>
          </ul>
          <div :if={!@root and @asks != []} id={"asks-#{@nid}"} class="needs node-needs">
            <.ask_card :for={a <- @asks} a={a} />
          </div>
          <.live_component module={PoliankaWeb.Controls.SessionCards} id="sx" nid={@nid} tid={@tid} root={@root} rev={length(@asks)} />
          <div class="composer">
            <form id={"composer-#{@nid}"} phx-submit="send" phx-hook="Draft" data-draft={"draft:#{@nid}"}>
              <input type="hidden" name="idem" value="" data-idem />
              <.composer_status s={@s} queued={queued(@pending)} />
              <div class="box">
                <label class="sr-only" for={"msg-#{@nid}"}>Message {g(@s, :name)}</label>
                <textarea id={"msg-#{@nid}"} name="text" rows="1" phx-update="ignore" data-submit data-grow
                  placeholder={if @root, do: "Tell the manager what you need…", else: "Message #{g(@s, :name)}…"}></textarea>
                <div class="bar">
                  <%!-- L3b slot: model + thinking picker --%>
                  <.live_component :if={@mp} module={@mp} id={"mp-#{@nid}"} form={"mpf-#{@nid}"} node={@s} read={@read} actions={@actions} />
                  <span :if={!@mp} class="chip model" id={"msum-#{@nid}"}><span class="mfull">{model_label(@s)} ▾</span></span>
                  <label class="attach" title="attach files or images"><PoliankaWeb.Sidebar.icon name="clip" /><span class="hide-phone">Attach</span><input type="file" multiple hidden data-attach /></label><span class="attached" id={"attached-#{@nid}"} phx-update="ignore"></span>
                  <.ctx_usage s={@s} nid={@nid} />
                  <.composer_mode s={@s} />
                </div>
              </div>
              <p :if={@send_error} class="banner danger small" id={"senderr-#{@nid}"} phx-click="dismiss_error">{@send_error}</p>
            </form>
            <%!-- the model picker's own form: outside the composer form (forms can't nest) --%>
            <PoliankaWeb.Controls.ModelPicker.form_shell :if={@mp} id={"mpf-#{@nid}"} target={"#mp-#{@nid}"} />
          </div>
          {pin_script(@nid)}
        </div>
        <%!-- manager page: asks, access, Start and action cards and their outcomes sit inline in the transcript at their time (Timeline.cards), no separate rail --%>
      </div>
      <PoliankaWeb.JobSheet.sheet nid={@nid} job={@job_sheet} />
      <PoliankaWeb.CardPop.popup cards={@cards} pop={@card_pop} extra={@card_extra} />
    </PoliankaWeb.Layouts.app>
    """
  end

  defp truthy(v), do: v in [true, 1, "1", "true"]

  # Runs while the dead render is parsed (stylesheets are loaded by then, nothing painted yet): put the
  # transcript's scroller at the bottom before the first frame, so the page opens on the newest
  # message without a visible scroll. Inert after LiveView patches (scripts are not re-run).
  defp pin_script(nid) do
    Phoenix.HTML.raw(~s|<script>(function(){try{history.scrollRestoration="manual";var e=document.getElementById("transcript-#{nid}");| <>
      ~s|for(var n=e&&e.parentElement;n&&n!==document.body;n=n.parentElement){var o=getComputedStyle(n).overflowY;| <>
      ~s|if((o==="auto"\|\|o==="scroll")&&n.scrollHeight>n.clientHeight+1){n.scrollTop=n.scrollHeight;return}}| <>
      ~s|var s=document.scrollingElement\|\|document.documentElement;s.scrollTop=s.scrollHeight}catch(x){}})();</script>|)
  end

  defp model_label(s) do
    m = case g(s, :model) do m when m in [nil, ""] -> "default model"; m -> m |> to_string() |> String.split("/") |> List.last() end
    t = case g(s, :thinking) do t when t in [nil, ""] -> "default thinking"; t -> t end
    "#{m} · #{t}"
  end

  attr :s, :map, required: true
  attr :nid, :string, required: true
  attr :tid, :any
  attr :tname, :any
  attr :root, :boolean, default: false
  attr :online, :boolean, default: true
  attr :jobs, :integer, default: 0
  attr :jb, :any, default: nil
  attr :has_report, :boolean, default: false
  attr :jobs_dlg, :any, default: nil, doc: "the open job list (%{jobs, now}) or nil"
  attr :dec, :list, default: [], doc: "open asks for the top-bar Decisions control"
  attr :names, :map, default: %{}
  attr :tabs, :any, default: nil

  def shead(assigns) do
    s = assigns.s
    status = to_string(g(s, :status) || "idle")
    online = Map.get(assigns, :online, true)
    cost = num(g(s, :cost_usd)) || num(g(s, :cost))
    roll = num(g(s, :rollup_cost))
    shown = if roll && cost && roll > cost + 0.005, do: roll, else: roll || cost
    disp = PoliankaWeb.Sidebar.disp(Map.put(s, "_offline", !online))
    disp = to_string(if disp == status, do: g(s, :display_status) || disp, else: disp)

    assigns =
      assign(assigns,
        status: if(disp == "starting", do: "working", else: disp),
        slabel: cond do
          disp == "complete" -> "✔Completed"
          disp == "starting" -> "Starting up"
          true -> disp |> String.replace("_", " ") |> String.capitalize()
        end,
        cost: shown,
        sigma: roll && cost && roll > cost + 0.005,
        own_cost: cost,
        roll: roll,
        harness: g(s, :harness),
        mode: g(s, :mode),
        online: online,
        access: g(s, :access),
        access_pending: PoliankaWeb.Sidebar.access_pending?(s),
        title: if(assigns.root, do: assigns.tname || g(s, :name), else: g(s, :name) || assigns.nid)
      )

    ~H"""
    <PoliankaWeb.Components.PageHead.head row_id={"status-#{@nid}"} tabs_id={"sess-tabs-#{@nid}"} status={@status} status_label={@slabel} title={@title}
      tabs={@tabs || sess_tabs(@root, @tid, @nid, true, :chat)}>
      <:crumb><a :if={!@root} href={"/t/#{@tid}"}>{@tname}</a><span :if={@root}>Topic</span></:crumb>
      <:main>
          <a :if={!@root && @mode} class={"chip k-#{@mode}"} href={"/n/#{@nid}/mode"}><span>{@mode}</span></a>
          <span :if={@harness && @harness != "pi"} class="chip">{@harness}</span>
          <span :if={@access_pending} class="chip warn" id={"accpend-#{@nid}"} title="allowed access applies when the sandbox relaunches, at the next tool call">access pending</span>
          <span :if={!@online} class="chip warn" title="the workstation is not connected; you are looking at the last copy">offline</span>
          <.archived_chips s={@s} root={@root} topic={assigns[:topic_row]} />
      </:main>
      <:side>
          <PoliankaWeb.Components.Decisions.chip open={@dec} names={@names} nid={@nid} tid={@tid} />
          <PoliankaWeb.Components.Jobs.chip :if={@jb} badge={@jb} nid={@nid} />
          <span id="jobs-host" phx-hook="JobsHost" data-nid={@nid} hidden></span>
          <div :if={@jobs_dlg && @jobs_dlg[:jobs]} id="jobs-live">
            <PoliankaWeb.Components.Jobs.pop jobs={@jobs_dlg.jobs} now={@jobs_dlg.now} on_close="jobs_close" />
          </div>
          <button :if={!@jb and @jobs > 0} type="button" class="chip jobs" data-jobs-pop={@nid} title={"#{@jobs} job(s) running"}>⧗ <span class="jn">{@jobs}</span></button>
          <span class="chpop-anchor" phx-click-away={pop_hide("costpop-#{@nid}")}>
            <button type="button" class="cost" aria-haspopup="true" aria-controls={"costpop-#{@nid}"} phx-click={pop_toggle("costpop-#{@nid}")}
              title={"Cost so far#{if @sigma, do: " (incl. sub-sessions)"}"}>{PoliankaWeb.Sidebar.money(@cost, "$0")}{if @sigma, do: " Σ"}</button>
            <div class="chpop cpop" id={"costpop-#{@nid}"} hidden phx-window-keydown={pop_hide("costpop-#{@nid}")} phx-key="Escape">
              <div class="chpop-h">Cost so far</div>
              <div class="kv"><span>This session</span><b>{PoliankaWeb.Sidebar.money(@own_cost, "$0")}</b></div>
              <div :if={@roll} class="kv"><span>With sub-sessions</span><b>{PoliankaWeb.Sidebar.money(@roll, "$0")}</b></div>
            </div>
          </span>
          <span :if={@online} class="controls">
            <button type="button" class="btn ghost" phx-click="menu" phx-value-open="1" aria-label="Session menu" title="More">⋯</button>
          </span>
      </:side>
    </PoliankaWeb.Components.PageHead.head>
    """
  end

  @doc "The tabs of a session (or, for the manager, its topic): Chat, Overview | Research, Development."
  def sess_tabs(root, tid, nid, _show, on, extra \\ %{}) do
    [%{id: "sess-tab-chat", label: "Chat", href: "/n/#{nid}", on: on == :chat}] ++
      if(root && tid, do: [Map.merge(%{id: "sess-tab-ov", label: "Overview", href: "/t/#{tid}/overview", on: on == :overview}, extra[:overview] || %{})], else: []) ++
      if(root && tid, do: [], else: [Map.merge(%{id: "sess-tab-report", label: "Research", href: "/n/#{nid}/report", on: on == :research}, extra[:research] || %{}),
       Map.merge(%{id: "sess-tab-dev", label: "Development", href: "/n/#{nid}/report?tab=dev", on: on == :dev}, extra[:dev] || %{})])
  end

  # header chip popovers: client-side JS ops (sticky across patches), closed by click-away / Esc
  defp pop_toggle(id), do: Phoenix.LiveView.JS.toggle_attribute({"hidden", "hidden"}, to: "#" <> id)
  defp pop_hide(id), do: Phoenix.LiveView.JS.set_attribute({"hidden", "hidden"}, to: "#" <> id)

  defp num(n) when is_number(n), do: n * 1.0
  defp num(_), do: nil

  attr :s, :map, required: true
  attr :nid, :string, required: true

  defp ctx_usage(assigns) do
    used = g(assigns.s, :context_tokens)
    win = g(assigns.s, :context_window)

    if is_number(used) and is_number(win) and win > 0 do
      pct = round(used * 100 / win)
      level = cond do
        pct >= 95 -> " high"
        pct >= 80 -> " warn"
        true -> ""
      end
      assigns = assign(assigns, used: used, win: win, pct: pct, level: level)

      ~H"""
      <span class={"ctxu#{@level}"} id={"ctxu-#{@nid}"} title={"Context: #{grp(@used)} of #{grp(@win)} tokens (#{@pct}%)"}>
        <span class="ctxu-t">{kfmt(@used)} / {kfmt(@win)}</span><span class="ctxu-b"><i style={"width:#{min(@pct, 100)}%"}></i></span><span class="ctxu-p hide-phone">{@pct}%</span>
      </span>
      """
    else
      ~H""
    end
  end

  @cache_keep 400

  @doc """
  Cache usage of the loaded assistant messages, keyed by entry id: `{ord, cache_read, prompt}` where prompt =
  input + cache_read + cache_write (pi usage: input excludes the cached part). Only entries whose usage carries
  `cache_read` count; the newest #{@cache_keep} are kept.
  """
  def cache_track(us, entries) do
    new =
      for e <- entries, b = g(e, :body) || %{}, u = g(b, :usage) || g(e, :usage), is_map(u),
          read = g(u, :cache_read), is_number(read), into: %{} do
        prompt = read + num0(g(u, :input)) + num0(g(u, :cache_write))
        {to_string(g(e, :entry_id) || g(b, :entry_id)), {g(e, :ord) || 0, read, prompt}}
      end

    us = Map.merge(us || %{}, new)
    if map_size(us) > @cache_keep, do: us |> Enum.sort_by(fn {_, {o, _, _}} -> -o end) |> Enum.take(@cache_keep) |> Map.new(), else: us
  end

  defp num0(n) when is_number(n), do: n
  defp num0(_), do: 0

  @doc "Cache hit of the last request and of all loaded ones: %{pct, read, prompt, all_pct, all_read, all_prompt, n} or nil."
  def cache_stat(us) do
    vals = us |> Map.values() |> Enum.filter(fn {_, _, p} -> p > 0 end)

    case Enum.max_by(vals, fn {o, _, _} -> o end, fn -> nil end) do
      nil -> nil
      {_, read, prompt} ->
        ar = vals |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        ap = vals |> Enum.map(&elem(&1, 2)) |> Enum.sum()
        %{pct: round(read * 100 / prompt), read: read, prompt: prompt, all_pct: round(ar * 100 / ap), all_read: ar, all_prompt: ap, n: length(vals)}
    end
  end

  @doc false
  # follow-ups sent with After turn that the transcript doesn't show yet (cleared when their row lands)
  def queued(pending) do
    for p <- List.wrap(pending), p[:mode] == :follow_up, is_binary(p[:text]), p[:text] != "",
        pend_state(p) in [:sending, :queued, :delivered], do: p
  end

  defp kfmt(n) when n >= 1_000_000, do: trim0(n / 1_000_000) <> "M"
  defp kfmt(n) when n >= 1000, do: "#{round(n / 1000)}k"
  defp kfmt(n), do: "#{n}"
  defp trim0(f), do: f |> Float.round(1) |> :erlang.float_to_binary(decimals: 1) |> String.replace_suffix(".0", "")

  defp grp(n), do: n |> round() |> Integer.to_string() |> String.reverse() |> String.replace(~r/(\d{3})(?=\d)/, "\\1,") |> String.reverse()

  # session id -> name for the Decisions control, from the inline ask cards (Timeline.cards' `from`)
  defp dec_names(cards) do
    for %{_card: :ask, row: row, from: from} <- List.wrap(cards), from not in [nil, ""],
        node = g(row, :node) || g(row, :session), node != nil, into: %{}, do: {to_string(node), from}
  end



  @doc false
  def job_event?(e) do
    t = to_string(g(e, :type) || "")
    String.starts_with?(t, "subagent.") or String.starts_with?(t, "watch.") or String.starts_with?(t, "job.") or
      t in ~w(session.status session.stopped session.completed)
  end

  defp schedule_jobs(socket) do
    if socket.assigns[:jobs_pending] do
      socket
    else
      Process.send_after(self(), :jobs_refresh, @jobs_debounce_ms)
      assign(socket, :jobs_pending, true)
    end
  end

  defp refresh_jobs(socket) do
    if socket.assigns[:jobs_dlg] == nil and socket.assigns[:node] != nil, do: refresh_badge(socket), else: refresh_jobs_full(socket)
  end

  # no dialog open: only the badge, from the slim memoized topic read (Jobs.pop reads the whole topic)
  defp refresh_badge(socket) do
    node = socket.assigns.node
    tid = topic_id(node)

    case tid && job_badge(socket.assigns.nid, node, tid) do
      %{} = jb -> assign(socket, jb: jb, jobs: jb[:n] || socket.assigns[:jobs] || 0)
      _ -> socket
    end
  end

  defp refresh_jobs_full(socket) do
    case socket.assigns[:nid] && PoliankaWeb.Read.Jobs.pop(socket.assigns.nid) do
      {:ok, j} ->
        jb = j.badge
        jobs = (jb && jb.n) || socket.assigns[:jobs] || 0
        socket = assign(socket, jb: jb, jobs: jobs)
        if socket.assigns[:jobs_dlg], do: assign(socket, :jobs_dlg, %{jobs: j, now: PoliankaWeb.Read.Jobs.now_s()}), else: socket

      _ ->
        socket
    end
  end

  @impl true
  # the result carries the nid it was read for: a patch to another session between start and finish must drop it
  def handle_async(:post_cards, {:ok, {nid, cards}}, socket) when is_list(cards) do
    if nid == socket.assigns.nid, do: {:noreply, merge_cards(socket, cards)}, else: {:noreply, socket}
  end

  def handle_async(:post_cards, _, socket), do: {:noreply, socket}

  defp msg_status_on?(socket) do
    case socket.assigns[:node] && topic_id(socket.assigns.node) do
      tid when is_binary(tid) -> Polianka.Flags.on?(tid, :message_status)
      _ -> false
    end
  end

  # flag :message_status: the projected state of each command the page knows, keyed by command id
  defp load_msg_status(socket) do
    ids = Enum.map(socket.assigns[:cmds] || [], & &1["id"]) ++ Enum.map(socket.assigns[:pending] || [], & &1[:cid])

    ids = ids |> Enum.filter(&is_binary/1) |> Enum.uniq()

    with true <- msg_status_on?(socket),
         {:ok, rows} <- if(ids == [], do: {:ok, []}, else: Data.read(:message_status, [socket.assigns.nid, [ids: ids]])) do
      assign(socket, msg_status: Map.new(rows, &{&1["cmd_id"], &1}))
    else
      _ -> socket
    end
  end
end
