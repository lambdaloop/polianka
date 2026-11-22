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
  on_mount PoliankaWeb.JobSheet
  on_mount PoliankaWeb.CardPop
  import PoliankaWeb.SessionLive.Components
  alias PoliankaWeb.Components.Data
  import Data, only: [g: 2]

  @page 100
  # first paint: the newest @first entries only; older pages load on scroll-up (hook TxStick)
  @first 40
  @max_dom 1000
  # the dead render's reads are kept this long for the connected mount of the same page
  @snap_ms 10_000
  @cache :polianka_web_page_cache

  @impl true
  def mount(%{"nid" => nid}, _session, socket) do
    socket =
      socket
      |> assign(blank(nid))
      |> stream_configure(:entries, dom_id: &entry_dom_id/1)
      |> stream(:entries, [])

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
     pending: [], partial: nil, calls: %{}, asks: [], decided: [], cards: [], card_lo: :unloaded, cache_us: %{}, menu_open: false, send_error: nil, page_title: "polianka"]
  end

  defp switch(socket, nid) do
    old = socket.assigns.nid
    Phoenix.PubSub.unsubscribe(Polianka.PubSub, "node:" <> old)

    if tid = socket.assigns.node && topic_id(socket.assigns.node) do
      Phoenix.PubSub.unsubscribe(Polianka.PubSub, "topic:" <> tid)
      Phoenix.PubSub.unsubscribe(Polianka.PubSub, "stream:" <> tid)
    end

    socket
    |> assign(blank(nid))
    |> assign(job_sheet: nil, card_pop: nil, card_extra: nil)
    |> stream(:entries, [], reset: true)
    |> load(nid)
  end

  # Dead render: every read runs concurrently and the result is kept briefly; the connected mount
  # renders that snapshot (no second round of reads before the join reply) and resyncs right after.
  # A prefetch (sidebar hover, `warm/1`) leaves the same kind of snapshot for a live patch.
  defp load(socket, nid) do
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
          if tid = topic_id(node) do
            Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> tid)
            # live text and finished messages relayed from a TS root's /ws/ext stream frames
            Phoenix.PubSub.subscribe(Polianka.PubSub, "stream:" <> tid)
          end
          if resync? == true, do: send(self(), :resync)
          if resync? == :late, do: late(nid, tid_of(node))
        end

        socket
        |> assign(tname: topic_name_of(d.topic))
        |> assign(head_info(node, nid, d))
        |> assign(node: node, page_title: "#{g(node, :name) || nid} · polianka", cards: d.cards)
        |> apply_page(d.page)
        |> apply_asks(d.asks)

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
        topic: if(tid, do: fn -> memo({:topic, tid}, fn -> Data.read(:topic, [tid]) end) end, else: no),
        watches: if(tid && not late?, do: fn -> Data.read(:watches, [tid]) end, else: no),
        page: fn -> Data.read(:transcript, [nid, [before: nil, limit: @first]]) end,
        asks: fn -> Data.read(:open_asks, [nid]) end,
        cards: fn -> memo({:cards, nid}, fn -> PoliankaWeb.Read.Timeline.cards(nid, tid, root) end) end,
        report: if(tid && not root && not late?, do: fn -> report?(tid, nid) end, else: fn -> false end)
      ]

      res =
        jobs
        |> Enum.map(fn {k, f} -> {k, Task.async(f)} end)
        |> Map.new(fn {k, t} -> {k, Task.await(t, 5_000)} end)

      {:ok, Map.put(res, :node, node)}
    end
  end

  # short-lived memo for the two slowest mount reads (topic row, inline cards); live events refresh them anyway
  defp memo(key, f) do
    now = System.monotonic_time(:millisecond)

    case snap_on?() && :ets.lookup(@cache, {:memo, key}) do
      [{_, at, v}] when now - at < 5_000 ->
        if now - at > 1_000, do: Task.start(fn -> :ets.insert(@cache, {{:memo, key}, System.monotonic_time(:millisecond), f.()}) end)
        v

      _ ->
        v = f.()
        if snap_on?(), do: :ets.insert(@cache, {{:memo, key}, now, v})
        v
    end
  rescue
    ArgumentError -> f.()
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

  defp put_snap(nid, {:ok, _} = snap) do
    if snap_on?(), do: :ets.insert(@cache, {{:sess, nid}, System.monotonic_time(:millisecond), snap})
  rescue
    ArgumentError -> :ok
  end

  defp put_snap(_, _), do: :ok

  defp take_snap(nid) do
    with true <- snap_on?(),
         [{_, at, snap}] <- :ets.lookup(@cache, {:sess, nid}),
         true <- System.monotonic_time(:millisecond) - at < @snap_ms do
      snap
    else
      _ -> nil
    end
  rescue
    ArgumentError -> nil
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
      case PoliankaWeb.Read.Jobs.pop(nid) do
        {:ok, j} -> j.badge
        _ -> nil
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
  end

  defp apply_page(socket, res, keep \\ nil) do
    case res do
      {:ok, page} ->
        entries = g(page, :entries) || []
        first? = socket.assigns.cursor == nil and socket.assigns.empty
        cur = socket.assigns.cursor
        # a refresh never inserts what lies before the first page (it would land at the bottom)
        entries = if first? or not is_number(cur), do: entries, else: Enum.filter(entries, &(not is_number(g(&1, :ord)) or g(&1, :ord) >= cur))
        entries = if keep, do: Enum.filter(entries, keep), else: entries
        entries = PoliankaWeb.Read.Timeline.merge(entries, socket.assigns.cards, complete: first? and g(page, :cursor) == nil, open_last: first?)
        {paired, socket} = pair(entries, socket)
        socket = Enum.reduce(paired, socket, &stream_insert(&2, :entries, &1, limit: -@max_dom))
        socket = assign(socket, cache_us: cache_track(socket.assigns.cache_us, entries))
        top = entries |> Enum.map(&g(&1, :ord)) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> socket.assigns.top end)
        top = if socket.assigns.top && top && socket.assigns.top > top, do: socket.assigns.top, else: top

        socket
        |> assign(empty: socket.assigns.empty and entries == [], top: top)
        |> then(fn s -> if first?, do: assign(s, cursor: g(page, :cursor), more: g(page, :cursor) != nil), else: s end)
        |> clear_pending(entries)
        |> then(fn s -> if first?, do: assign(s, card_lo: card_lo(entries, g(page, :cursor))), else: s end)

      {:error, _} ->
        assign(socket, tx_error: true)
    end
  end

  # A tool call and its result are one row (keyed by call id, like the Python hub): the call carries
  # its result (`_res`), the result entry stays in the stream as a hidden placeholder. A result whose
  # call arrived in an earlier batch re-inserts that call (same dom id, updates in place).
  defp pair(entries, socket) do
    cid = fn e -> g(g(g(e, :body) || %{}, :tool) || %{}, :call_id) end
    kind = fn e -> to_string(g(e, :kind)) end
    results = for e <- entries, kind.(e) == "tool_result", c = cid.(e), into: %{}, do: {c, e}
    known = socket.assigns[:calls] || %{}
    in_batch = for e <- entries, kind.(e) == "tool_call", c = cid.(e), into: MapSet.new(), do: c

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
      match?({:ok, l} when is_list(l), res) -> assign(socket, asks: elem(res, 1))
      true -> socket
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
  defp load_cards(socket, root) do
    cards = PoliankaWeb.Read.Timeline.cards(socket.assigns.nid, topic_id(socket.assigns.node), root)
    old = MapSet.new(socket.assigns.cards)
    lo = socket.assigns.card_lo

    socket =
      cards
      |> Enum.reject(&MapSet.member?(old, &1))
      |> Enum.filter(&card_in_window?(&1, lo))
      |> Enum.reduce(socket, &stream_insert(&2, :entries, &1))

    assign(socket, cards: cards)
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
    users = for e <- entries, to_string(g(e, :kind)) == "user", do: {g(e, :idem), String.trim(to_string(g(e, :text) || g(g(e, :body), :text)))}

    pending =
      Enum.reject(socket.assigns.pending, fn p ->
        Enum.any?(users, fn {idem, text} -> idem == p.idem or text == String.trim(p.text) end)
      end)

    assign(socket, pending: pending)
  end

  @impl true
  def handle_event("load_older", _p, %{assigns: %{cursor: nil}} = socket), do: {:noreply, socket}

  def handle_event("load_older", _p, socket) do
    case Data.read(:transcript, [socket.assigns.nid, [before: socket.assigns.cursor, limit: @page]]) do
      {:ok, page} ->
        entries = g(page, :entries) || []
        entries = PoliankaWeb.Read.Timeline.merge(entries, socket.assigns.cards, complete: g(page, :cursor) == nil, newest: false)
        {paired, socket} = pair(entries, socket)
        socket = paired |> Enum.reverse() |> Enum.reduce(socket, &stream_insert(&2, :entries, &1, at: 0))
        socket = assign(socket, cache_us: cache_track(socket.assigns.cache_us, entries))
        lo = card_lo(entries, g(page, :cursor))
        lo = if is_number(socket.assigns.card_lo) and is_number(lo), do: min(lo, socket.assigns.card_lo), else: lo
        {:noreply, assign(socket, cursor: g(page, :cursor), more: g(page, :cursor) != nil, empty: false, card_lo: lo)}

      {:error, _} ->
        {:noreply, assign(socket, send_error: "Couldn't load earlier messages, try again.")}
    end
  end

  def handle_event("send", p, socket) do
    text = to_string(p["text"] || "")
    idem = present(p["idem"]) || "web-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    mode = case p["as"] do "steer" -> :steer; "follow_up" -> :follow_up; _ -> :send end

    cond do
      String.trim(text) == "" and not PoliankaWeb.Uploads.any?(p) ->
        {:noreply, assign(socket, send_error: "Nothing to send: type a message or attach a file.")}

      Enum.any?(socket.assigns.pending, &(&1.idem == idem)) ->
        {:noreply, socket}

      true ->
        sent =
          if PoliankaWeb.Uploads.any?(p),
            do: PoliankaWeb.Uploads.send(socket.assigns.nid, text, p, mode: mode, idem: idem),
            else: Data.act(:send, [socket.assigns.nid, text, [mode: mode, idem: idem]])

        case sent do
          {:ok, _cmd} ->
            {:noreply,
             socket
             |> assign(send_error: nil, pending: socket.assigns.pending ++ [%{idem: idem, text: text, mode: mode}])
             |> push_event("sent", %{nid: socket.assigns.nid, idem: idem})}

          {:error, :empty_message} ->
            {:noreply, assign(socket, send_error: "Nothing to send: the attachment isn't uploaded yet, wait for the ✓ and try again.")}

          {:error, reason} ->
            {:noreply, assign(socket, send_error: "Not sent (#{fmt(reason)}): your draft is kept, try again.")}
        end
    end
  end

  def handle_event("abort", _p, socket) do
    case Data.act(:abort, [socket.assigns.nid]) do
      {:ok, _} -> {:noreply, socket}
      {:error, r} -> {:noreply, assign(socket, send_error: "Stop failed (#{fmt(r)}).")}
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
          {:noreply, assign(socket, send_error: "Answer not sent (#{fmt(r)}).")}
      end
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

  # ⋯ sends open=1; the sheet's Close / Esc send no value (closes). Explicit state, so a client-side close never desyncs it.
  def handle_event("menu", p, socket), do: {:noreply, assign(socket, menu_open: p["open"] in ["1", true])}
  def handle_event("dismiss_error", _p, socket), do: {:noreply, assign(socket, send_error: nil)}

  @impl true
  def handle_info({:events, evs}, socket), do: {:noreply, on_events(socket, evs)}
  def handle_info({:topic_events, _tid, evs}, socket), do: {:noreply, on_events(socket, evs)}

  # live partial text from Session.Server's "node:" broadcast: {:stream, nid, jcode_event}
  def handle_info({:stream, _nid, %{} = ev}, socket), do: {:noreply, on_stream(socket, ev)}
  def handle_info({:stream, %{} = ev}, socket), do: {:noreply, on_stream(socket, ev)}

  def handle_info({:ext_stream, _tid, %{"node" => node, "ev" => %{} = ev}}, socket) do
    if to_string(node) == socket.assigns.nid, do: {:noreply, on_ext_stream(socket, ev)}, else: {:noreply, socket}
  end

  def handle_info({:control_done, _op, _nid}, socket), do: {:noreply, socket |> assign(menu_open: false) |> refresh_node()}
  def handle_info({:late, nid, d}, %{assigns: %{nid: nid, node: node}} = socket) when not is_nil(node),
    do: {:noreply, assign(socket, Map.delete(head_info(node, nid, d), :topic_online))}

  def handle_info({:late, _, _}, socket), do: {:noreply, socket}

  def handle_info({:root_asks, nid}, %{assigns: %{nid: nid, node: node}} = socket) when not is_nil(node),
    do: {:noreply, load_asks(socket)}

  def handle_info({:root_asks, _}, socket), do: {:noreply, socket}

  def handle_info(:resync, socket), do: {:noreply, if(socket.assigns.node, do: resync(socket), else: socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @doc false
  def on_stream(socket, ev) do
    case g(ev, :ev) || g(ev, :kind) do
      "text_delta" -> assign(socket, partial: (socket.assigns.partial || "") <> to_string(g(ev, :text) || ""))
      k when k in ["text_done", "turn_done", "turn_stopped", "turn_failed", "end", "done", :end, :done] -> assign(socket, partial: nil)
      _ -> socket
    end
  end

  @doc false
  def on_ext_stream(socket, ev) do
    case ev do
      %{"type" => "message_update", "delta" => %{"type" => "text_delta", "delta" => d}} when is_binary(d) ->
        assign(socket, partial: (socket.assigns.partial || "") <> d)

      %{"type" => "message_start", "role" => "assistant"} ->
        assign(socket, partial: nil)

      %{"type" => t} when t in ["message_end", "agent_end"] ->
        socket |> assign(partial: nil) |> load_latest()

      _ ->
        socket
    end
  end

  defp on_events(socket, evs) do
    nid = socket.assigns.nid
    mine = Enum.filter(List.wrap(evs), fn e -> n = g(e, :node) || g(e, :nid); n == nil or to_string(n) == nid end)

    cond do
      mine != [] -> socket |> assign(partial: nil) |> refresh_node() |> load_latest() |> load_asks()
      truthy(g(socket.assigns.node, :is_root)) and Enum.any?(List.wrap(evs), &PoliankaWeb.Read.Timeline.card_event?/1) -> load_asks(socket)
      true -> socket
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
  defp fmt(r) when is_atom(r), do: Atom.to_string(r) |> String.replace("_", " ")
  defp fmt(r), do: inspect(r)

  defp controls_mod(m), do: if(Code.ensure_loaded?(m), do: m)

  @impl true
  def render(%{node: nil} = assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app mainclass="sessmain" side={assigns[:side]} cur_topic={assigns[:cur_topic]}>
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
      side={assigns[:side]}
      cur_topic={assigns[:cur_topic] || topic_id(@node)}
    >
      <:crumbs><a href={"/t/#{@tid}"}>{@tname}</a><span class="sep">›</span>{g(@s, :name)}</:crumbs>
      <.shead :if={!@root} s={@s} nid={@nid} tid={@tid} tname={@tname} root={false} online={assigns[:topic_online] != false} jobs={assigns[:jobs] || 0} jb={assigns[:jb]} has_report={assigns[:has_report] || false} dec={@asks} names={dec_names(@cards)} />
      <%!-- L3b slot: session menu (resume / kill / reopen / complete) --%>
      <.live_component :if={@sm && @menu_open} module={@sm} id="smenu" node={Map.merge(%{"topic" => @tid, "topic_name" => @tname}, Map.new(@s, fn {k, v} -> {to_string(k), v} end))} show={true}
        actions={@actions} notify={self()} on_close={Phoenix.LiveView.JS.push("menu")} />
      <div class={"session-grid#{if @root, do: " qgrid"}"} id={"sg-#{@nid}"} data-pane="chat">
        <div class={"tx#{if @root, do: " qchat"}"} data-transcript-node={@nid} data-root={@root && "1"}>
          <.shead :if={@root} s={@s} nid={@nid} tid={@tid} tname={@tname} root={true} online={assigns[:topic_online] != false} jobs={assigns[:jobs] || 0} jb={assigns[:jb]} has_report={assigns[:has_report] || false} dec={@asks} names={dec_names(@cards)} />
          <div :if={@root} class="hdr-ops row">
            <button class="btn sm ghost" phx-click="topic_op" phx-value-op="pause_all">⏸ Pause all</button>
            <button class="btn sm ghost" phx-click="topic_op" phx-value-op="resume_all">▶ Resume all</button>
            <button class="btn sm danger" phx-click="topic_op" phx-value-op="stop_all" data-confirm="Stop every working session?">■ Stop all</button>
            <button class="btn sm ghost" phx-click="topic_op" phx-value-op="hold">✋ Hold</button>
          </div>
          <div :if={@more} class="tx-more" style="text-align:center">
            <button class="btn sm ghost" phx-click="load_older" data-load-older>Load earlier messages</button>
          </div>
          <div id={"transcript-#{@nid}"} aria-live="polite" phx-update="stream" phx-hook="TxStick">
            <.entry :for={{id, e} <- @streams.entries} id={id} e={e} q={@root} me={g(@node, :name)} />
          </div>
          <div :if={@empty and not @more} class="empty tx-empty" style="margin:var(--s4) 0">
            <div class="em-ico">💬</div><div class="em-title">No messages yet</div>
            <p>The conversation will appear here once the workstation sends it.</p>
          </div>
          <div id={"live-#{@nid}"} class="partial" hidden={is_nil(@partial)}>
            <div :if={@partial} class="entry assistant streaming">{para(@partial)}</div>
          </div>
          <div id={"pending-#{@nid}"} class="pending" role="status" aria-live="polite">
            <div :for={p <- @pending} class="entry user pend" id={"pend-#{p.idem}"} data-idem={p.idem}>
              <div class="bubble">{para(p.text)}<span class="tiny muted pend-state">{if p.mode == :follow_up, do: "queued", else: "sending…"}</span></div>
            </div>
          </div>
          <div :if={!@root and @asks != []} id={"asks-#{@nid}"} class="needs node-needs">
            <.ask_card :for={a <- @asks} a={a} />
          </div>
          <.live_component module={PoliankaWeb.Controls.SessionCards} id="sx" nid={@nid} tid={@tid} root={@root} rev={length(@asks)} />
          <div class="composer">
            <form id={"composer-#{@nid}"} phx-submit="send" phx-hook="Draft" data-draft={"draft:#{@nid}"}>
              <input type="hidden" name="idem" value="" data-idem />
              <div class="box">
                <label class="sr-only" for={"msg-#{@nid}"}>Message {g(@s, :name)}</label>
                <textarea id={"msg-#{@nid}"} name="text" rows="1" phx-update="ignore" data-submit data-grow
                  placeholder={if @root, do: "Tell the manager what you need…", else: "Message #{g(@s, :name)}…"}></textarea>
                <div class="bar">
                  <%!-- L3b slot: model + thinking picker --%>
                  <.live_component :if={@mp} module={@mp} id={"mp-#{@nid}"} form={"mpf-#{@nid}"} node={@s} read={@read} actions={@actions} />
                  <span :if={!@mp} class="chip model" id={"msum-#{@nid}"}><span class="mfull">{model_label(@s)} ▾</span></span>
                  <label class="attach" title="attach files or images"><PoliankaWeb.Sidebar.icon name="clip" /><span class="hide-phone">Attach</span><input type="file" multiple hidden data-attach /></label><span class="attached" id={"attached-#{@nid}"} phx-update="ignore"></span>
                  <.cache_hit us={@cache_us} nid={@nid} />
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
    m = to_string(g(s, :model) || "default") |> String.split("/") |> List.last()
    "#{m} · #{g(s, :thinking) || "off"}"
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
  attr :dec, :list, default: [], doc: "open asks for the top-bar Decisions control"
  attr :names, :map, default: %{}

  defp shead(assigns) do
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
        status: disp,
        slabel: if(disp == "complete", do: "✔Completed", else: disp |> String.replace("_", " ") |> String.capitalize()),
        cost: shown,
        sigma: roll && cost && roll > cost + 0.005,
        own_cost: cost,
        roll: roll,
        harness: g(s, :harness),
        mode: g(s, :mode),
        online: online,
        access: g(s, :access),
        title: if(assigns.root, do: assigns.tname || g(s, :name), else: g(s, :name) || assigns.nid)
      )

    ~H"""
    <div class="shead-wrap">
      <div :if={!@root} class="crumb hide-phone"><a href={"/t/#{@tid}"}>{@tname}</a><span class="sep">›</span></div>
      <div class="shead" id={"status-#{@nid}"}>
        <div class="sh-main">
          <h1 class="who">{@title}</h1>
          <span class={"pill p-#{@status}"}><span class={"dot s-#{@status}"}></span>{@slabel}</span>
          <a :if={!@root && @mode} class={"chip k-#{@mode}"} href={"/n/#{@nid}/mode"}><span>{@mode}</span></a>
          <span :if={@harness && @harness != "pi"} class="chip">{@harness}</span>
          <span :if={!@online} class="chip warn" title="the workstation is not connected; you are looking at the last copy">offline</span>
          <.archived_chips s={@s} root={@root} topic={assigns[:topic_row]} />
        </div>
        <div class="sh-side">
          <PoliankaWeb.Components.Decisions.chip open={@dec} names={@names} nid={@nid} tid={@tid} />
          <a :if={@has_report} class="btn primary sm rep-btn" href={"/n/#{@nid}/report"}><span class="rp-ic" aria-hidden="true">📑</span> Report</a>
          <span :if={@access} class="chpop-anchor" phx-click-away={pop_hide("accpop-#{@nid}")}>
            <button type="button" class="chip acc" id={"accchip-#{@nid}"} title="access" aria-haspopup="true" aria-controls={"accpop-#{@nid}"}
              phx-click={pop_toggle("accpop-#{@nid}")}><PoliankaWeb.Sidebar.icon name="lock" /><span class="acc-k">Access</span></button>
            <div class="chpop apop" id={"accpop-#{@nid}"} hidden phx-window-keydown={pop_hide("accpop-#{@nid}")} phx-key="Escape">
              <div class="chpop-h">Access</div>
              <.live_component module={PoliankaWeb.Controls.AccessEditor} id={"acc-ed-#{@nid}"} node={@s} notify={self()} />
            </div>
          </span>
          <PoliankaWeb.Components.Jobs.chip :if={@jb} badge={@jb} nid={@nid} />
          <button :if={!@jb and @jobs > 0} type="button" class="chip jobs" data-jobs-pop={@nid} title={"#{@jobs} job(s) running"}>⧗ <span class="jn">{@jobs}</span></button>
          <span :if={!@root} class="chpop-anchor" phx-click-away={pop_hide("viewpop-#{@nid}")}>
            <button type="button" class="chip view" aria-haspopup="true" aria-controls={"viewpop-#{@nid}"} phx-click={pop_toggle("viewpop-#{@nid}")}><span data-view-l>Everything</span> ▾</button>
            <div class="chpop vpop" id={"viewpop-#{@nid}"} hidden phx-window-keydown={pop_hide("viewpop-#{@nid}")} phx-key="Escape">
              <button :for={{k, l} <- [{"all", "Everything"}, {"msgs", "Messages"}, {"notools", "No tools"}, {"nothink", "No thinking"}, {"errors", "Errors"}]}
                type="button" data-txf-k={k} phx-click={pop_hide("viewpop-#{@nid}")}>{l}</button>
            </div>
          </span>
          <span :if={@cost} class="chpop-anchor" phx-click-away={pop_hide("costpop-#{@nid}")}>
            <button type="button" class="cost" aria-haspopup="true" aria-controls={"costpop-#{@nid}"} phx-click={pop_toggle("costpop-#{@nid}")}
              title={"Cost so far#{if @sigma, do: " (incl. sub-sessions)"}"}>{PoliankaWeb.Sidebar.money(@cost)}{if @sigma, do: " Σ"}</button>
            <div class="chpop cpop" id={"costpop-#{@nid}"} hidden phx-window-keydown={pop_hide("costpop-#{@nid}")} phx-key="Escape">
              <div class="chpop-h">Cost so far</div>
              <div class="kv"><span>This session</span><b>{PoliankaWeb.Sidebar.money(@own_cost || 0.0)}</b></div>
              <div :if={@roll} class="kv"><span>With sub-sessions</span><b>{PoliankaWeb.Sidebar.money(@roll)}</b></div>
            </div>
          </span>
          <span :if={@online} class="controls">
            <button type="button" class="btn ghost" phx-click="menu" phx-value-open="1" aria-label="Session menu" title="More">⋯</button>
          </span>
        </div>
      </div>
    </div>
    """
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

  attr :us, :map, required: true
  attr :nid, :string, required: true

  defp cache_hit(assigns) do
    case cache_stat(assigns.us) do
      nil -> ~H""
      c ->
        assigns = assign(assigns, c: c, level: if(c.pct < 50, do: " low", else: ""))

        ~H"""
        <span class={"cachehit#{@level}"} id={"cache-#{@nid}"}
          title={"Prompt cache hit. Last request: #{grp(@c.read)} of #{grp(@c.prompt)} input tokens from cache (#{@c.pct}%). Last #{@c.n} requests: #{grp(@c.all_read)} of #{grp(@c.all_prompt)} (#{@c.all_pct}%)."}>
          <span class="hide-phone">cache </span>{@c.pct}%
        </span>
        """
    end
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

end
