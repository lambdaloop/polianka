defmodule PoliankaWeb.SessionLive.Transcript do
  @moduledoc """
  Transcript stream, tool pairing, ask and inline-card loading for the session page.
  """
  use Phoenix.Component
  import Phoenix.LiveView
  alias Polianka.Machine.Pages, as: MachinePages
  alias Polianka.Pages.PageCursor
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.Folded
  alias PoliankaWeb.Read.{Home, Nodes, Timeline}
  alias PoliankaWeb.SessionLive.{Load, Model, Pending}
  alias PoliankaWeb.SessionLive.Cards
  alias PoliankaWeb.SessionLive.LiveTools
  alias PoliankaWeb.SessionLive.ThinkSum
  import PoliankaWeb.Components.Data, only: [g: 2]

  @page 100
  @max_dom 1000
  @atexts 20

  def load_latest(socket),
    do: apply_page(socket, Data.read(:transcript, [socket.assigns.nid, [before: nil, limit: @page]]))

  @doc """
  The records page cursor (`Polianka.Pages.PageCursor`, lane L): `{:page_cursor, nid}` starts it after a join,
  `{:page_tick, nid, ref}` pulls the view every `PageCursor.tick_ms/0` and applies what changed for this session
  (a hint the page missed shows within one tick). Changed rows are applied as a page delta; a deleted row reloads
  the latest page.

  On a machine's pages endpoint (`Polianka.Machine.Pages`, lane L2, no topic node in this BEAM) the cursor reads
  the homed topic's `topic.db` (store `{:machine, tid}`, opened per pull) and also pulls on every change hint
  (`{:page_tick, :hint, tid}`, `Polianka.Machine.Pages.hint_topic/1`), so a new record shows within a hint poll.
  """
  def page_cursor({:page_tick, :hint, tid}, %{assigns: %{page_cursor: %{topic: tid} = c}} = socket) do
    {res, delta} = pull(c)
    page_pulled(res, delta, socket)
  end

  def page_cursor({:page_cursor, nid}, %{assigns: %{nid: nid}} = socket) do
    case start(Model.topic_id(socket.assigns[:node]), nid) do
      nil ->
        assign(socket, :page_cursor, nil)

      c ->
        # one timer chain per visit: a tick of an earlier visit (A -> B -> A) carries a stale ref and stops
        ref = make_ref()
        Process.send_after(self(), {:page_tick, nid, ref}, PageCursor.tick_ms())
        assign(socket, page_cursor: c, page_tick: ref)
    end
  end

  def page_cursor({:page_tick, nid, ref}, %{assigns: %{nid: nid, page_cursor: %{} = c, page_tick: ref}} = socket) do
    {res, delta} = pull(c)
    Process.send_after(self(), {:page_tick, nid, ref}, PageCursor.tick_ms())
    page_pulled(res, delta, socket)
  end

  def page_cursor(_, socket), do: socket

  defp start(tid, nid) do
    if machine?(tid) do
      case MachinePages.call(tid, {:cursor_start, nid}) do
        {:ok, %PageCursor{} = c} ->
          Phoenix.PubSub.unsubscribe(Polianka.PubSub, MachinePages.hint_topic(tid))
          Phoenix.PubSub.subscribe(Polianka.PubSub, MachinePages.hint_topic(tid))
          %{c | store: {:machine, tid}}

        _ ->
          nil
      end
    else
      PageCursor.start(PageCursor.store(), tid, nid)
    end
  end

  defp machine?(tid),
    do:
      is_binary(tid) and MachinePages.running?() and Home.topic() == nil and
        tid in MachinePages.topics()

  # on a machine the pull and the reads of its delta run in the homed topic's node (one call); a node that does
  # not answer keeps the cursor and the next tick asks again
  defp pull(%PageCursor{store: {:machine, tid} = m} = c) do
    case MachinePages.call(tid, {:pull, %{c | store: nil}}) do
      {:ok, {res, delta}} -> {put_store(res, m), delta}
      {:error, why} -> {{:error, c, why}, nil}
    end
  end

  defp pull(c), do: pull_here(c)

  @doc false
  # the pull and the delta's reads on the cursor's own store (in the topic node)
  def pull_here(c) do
    case PageCursor.pull(c) do
      {:changed, c, changes} = res -> {res, page_delta(c, changes)}
      res -> {res, nil}
    end
  end

  defp put_store({:changed, c, ch}, m), do: {:changed, %{c | store: m}, ch}
  defp put_store({:same, c}, m), do: {:same, %{c | store: m}}
  defp put_store({:error, c, r}, m), do: {:error, %{c | store: m}, r}

  defp page_pulled({:changed, c, _}, delta, socket) do
    socket = socket |> assign(:page_cursor, c) |> PoliankaWeb.SessionLive.Refresh.refresh_node()

    case delta do
      {:ok, page} -> apply_page(socket, {:ok, page})
      :reload -> load_latest(socket)
    end
  end

  defp page_pulled({_, c}, _, socket), do: assign(socket, :page_cursor, c)
  defp page_pulled({:error, c, _}, _, socket), do: assign(socket, :page_cursor, c)

  @doc false
  # the changed rows as a transcript page (oldest first, cleaned like a read); a deleted row needs a full reload
  def page_delta(c, changes) do
    if Enum.any?(changes, &is_nil(&1.entry)) do
      :reload
    else
      entries = changes |> Enum.map(&Nodes.clean_entry(&1.entry)) |> Enum.sort_by(& &1["ord"])
      {res, calls} = Home.outside_pairs(c.store, c.session, entries, 2_000)
      {:ok, %{entries: entries, cursor: nil, ext_results: res, ext_calls: calls}}
    end
  end

  def apply_page(socket, res, keep \\ nil) do
    case res do
      {:ok, page} ->
        entries = g(page, :entries) || []
        first? = socket.assigns.cursor == nil and socket.assigns.empty
        cur = socket.assigns.cursor
        # a refresh never inserts what lies before the first page (it would land at the bottom)
        entries =
          if first? or not is_number(cur),
            do: entries,
            else: Enum.filter(entries, &(not is_number(g(&1, :ord)) or g(&1, :ord) >= cur))

        entries = if keep, do: Enum.filter(entries, keep), else: entries

        if not first? and out_of_order?(entries, socket) do
          socket
          |> reorder_reset()
          |> apply_page(res)
          |> Pending.reinsert()
        else
          apply_entries(socket, page, entries, first?)
        end

      {:error, _} ->
        assign(socket, tx_error: true)
    end
  end

  # B32 (TS 0c776d3): rows are placed by their one position key (ord). A stream insert lands at the bottom, so
  # an entry new to the page whose ord lies at or below the newest shown one (a late entry stored mid-session,
  # or one stored at the newest position, which pushes the shown row down) would show out of order: the page
  # rebuilds its newest window in ord order instead (rare; same dom ids, no dupes).
  defp out_of_order?(entries, socket) do
    top = socket.assigns.top
    ids = socket.assigns[:shown] || MapSet.new()

    is_number(top) and
      Enum.any?(entries, fn e ->
        o = g(e, :ord)
        is_number(o) and o <= top and not MapSet.member?(ids, Model.entry_key(e))
      end)
  end

  # One message, one row: a user row is known by its command id (base, without a resend's "~n"). A stored copy of a
  # row already on the page (a recovery replay wrote the same message again under another entry id) is skipped;
  # the command's row is also what hides its pending bubble (Pending.visible/2). Rows without a command id
  # (TUI input, hub notices) are shown as stored.
  def one_per_command(entries, socket) do
    seen = socket.assigns[:row_cmds] || %{}

    {out, {seen, skip}} =
      Enum.flat_map_reduce(entries, {seen, []}, fn e, {seen, skip} ->
        with "user" <- to_string(g(e, :kind)), c when is_binary(c) <- Model.row_cmd(e) do
          key = Model.entry_key(e)
          text = String.trim(to_string(g(g(e, :body) || %{}, :text) || g(e, :text)))

          case seen[c] do
            {^key, _} -> {[e], {seen, skip}}
            {_other, ^text} -> {[], {seen, [key | skip]}}
            _ -> {[e], {Map.put(seen, c, {key, text}), skip}}
          end
        else
          _ -> {[e], {seen, skip}}
        end
      end)

    # a skipped copy counts as shown: it is not "new to the page" (out_of_order? would rebuild on every refresh)
    shown = Enum.into(skip, socket.assigns[:shown] || MapSet.new())
    {out, assign(socket, row_cmds: seen, shown: shown)}
  end

  def card_events?(socket, evs) do
    Model.truthy(g(socket.assigns.node, :is_root)) and not Folded.live?(Model.topic_id(socket.assigns.node)) and
      Enum.any?(List.wrap(evs), &Timeline.card_event?/1)
  end

  def shown(socket, entries) do
    ids = for e <- entries, g(e, :entry_id), into: socket.assigns[:shown] || MapSet.new(), do: Model.entry_key(e)
    assign(socket, shown: ids, live_tools: LiveTools.settle(socket.assigns[:live_tools], entries))
  end

  defp reorder_reset(socket) do
    socket
    |> stream(:entries, [], reset: true)
    |> assign(
      cursor: nil,
      empty: true,
      top: nil,
      shown: MapSet.new(),
      row_cmds: %{},
      calls: %{},
      older_n: 0,
      more: false
    )
  end

  defp apply_entries(socket, page, entries, first?) do
    {entries, socket} = one_per_command(entries, socket)
    before = socket.assigns[:shown] || MapSet.new()
    moved? = not first? and Enum.any?(entries, &Model.new_row?(&1, before))
    socket = shown(socket, entries)

    entries =
      Timeline.merge(entries, socket.assigns.cards, complete: first? and g(page, :cursor) == nil, open_last: first?)

    {paired, socket} = pair(entries, socket, page)
    socket = Enum.reduce(paired, socket, &stream_insert(&2, :entries, &1, limit: -@max_dom))
    ThinkSum.ensure_all(entries)
    socket = assign(socket, cache_us: Model.cache_track(socket.assigns.cache_us, entries))

    socket
    |> track_tops(entries)
    |> then(fn s -> if first?, do: assign(s, cursor: g(page, :cursor), more: g(page, :cursor) != nil), else: s end)
    |> Pending.clear_pending(entries, moved?)
    |> then(fn s -> if first?, do: assign(s, card_lo: Model.card_lo(entries, g(page, :cursor))), else: s end)
  end

  # the newest stored ord shown (top) and the newest committed assistant message (atop)
  defp track_tops(socket, entries) do
    top = entries |> Enum.map(&g(&1, :ord)) |> Enum.reject(&is_nil/1) |> Enum.max(fn -> socket.assigns.top end)
    top = if socket.assigns.top && top && socket.assigns.top > top, do: socket.assigns.top, else: top
    # newest committed assistant message: once it lies past where the live draft began, the draft is a duplicate
    atop =
      for(e <- entries, to_string(g(e, :kind)) == "assistant_text", o = g(e, :ord), is_number(o), do: o)
      |> Enum.max(fn -> nil end)

    atop = Enum.max([atop, socket.assigns[:atop]] |> Enum.reject(&is_nil/1), fn -> nil end)

    atexts = recent_texts(entries, socket.assigns[:atexts] || [])

    assign(socket, empty: socket.assigns.empty and entries == [], top: top, atop: atop, atexts: atexts)
  end

  # newest committed assistant texts, trimmed, newest first: a replayed draft repeating one is dropped
  defp recent_texts(entries, prev) do
    entries
    |> Enum.filter(&(to_string(g(&1, :kind)) == "assistant_text" and is_number(g(&1, :ord))))
    |> Enum.sort_by(&g(&1, :ord), :desc)
    |> Enum.map(&String.trim(to_string(g(&1, :text) || "")))
    |> Enum.concat(prev)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.take(@atexts)
  end

  # A tool call and its result are one row (keyed by call id, like the Python hub): the call carries
  # its result (`_res`), the result entry stays in the stream as a hidden placeholder. A result whose
  # call arrived in an earlier batch re-inserts that call (same dom id, updates in place).
  # B87: a pair the page window cuts in two stays one row: `ext_results` (results stored after the page) attach
  # to their calls, a result whose call lies before the page (`ext_calls`) is hidden until that page loads.
  def pair(entries, socket, page) do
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
            e = Model.job_of(e, socket.assigns[:wmap] || %{})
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
      |> cap_calls()

    {paired, assign(socket, calls: calls)}
  end

  # the call memory keeps the newest 200 once it passes 400
  defp cap_calls(calls) do
    if map_size(calls) > 400,
      do: Map.new(Enum.take(Enum.sort_by(calls, fn {_, e} -> g(e, :ord) || 0 end, :desc), 200)),
      else: calls
  end

  # snapshot asks; a root page needs the topic-wide ask table (Timeline.load), so it reads it here
  def apply_asks(socket, res) do
    cond do
      Model.truthy(g(socket.assigns.node, :is_root)) and connected?(socket) and Load.snap_on?() ->
        # topic-wide asks + cards: right after the first paint
        send(self(), {:root_asks, socket.assigns.nid})
        socket

      Model.truthy(g(socket.assigns.node, :is_root)) and connected?(socket) ->
        load_asks(socket)

      Model.truthy(g(socket.assigns.node, :is_root)) ->
        socket

      match?({:ok, l} when is_list(l), res) ->
        socket |> assign(asks: elem(res, 1)) |> post_cards()

      true ->
        post_cards(socket)
    end
  end

  # the mount painted memo'd (possibly stale) cards; re-read them off the LiveView process after paint
  defp post_cards(socket) do
    if connected?(socket) do
      {nid, tid} = {socket.assigns.nid, Model.topic_id(socket.assigns.node)}
      start_async(socket, :post_cards, fn -> {nid, Timeline.cards(nid, tid, false)} end)
    else
      socket
    end
  end

  def load_asks(socket) do
    root = Model.truthy(g(socket.assigns.node, :is_root))

    case Timeline.load(socket.assigns.nid, Model.topic_id(socket.assigns.node), root) do
      {:ok, %{open: open, decided: decided}} -> assign(socket, asks: open, decided: decided)
      :error -> socket
    end
    |> load_cards(root)
  end

  # new or changed inline cards: same dom id updates in place, a new one lands at the bottom (it is the newest).
  # Cards older than the loaded transcript window stay out (they come in with "load older"), except open asks:
  # those must stay answerable, so an old open ask is shown at the bottom.
  defp load_cards(socket, root),
    do: Cards.merge(socket, Timeline.cards(socket.assigns.nid, Model.topic_id(socket.assigns.node), root))

  # "Load earlier messages": the page before the cursor, inserted at the top of the stream
  def load_older(%{assigns: %{cursor: nil}} = socket), do: socket
  def load_older(%{assigns: %{older_n: n}} = socket) when n >= @max_dom, do: socket

  def load_older(socket) do
    case Data.read(:transcript, [socket.assigns.nid, [before: socket.assigns.cursor, limit: @page]]) do
      {:ok, page} -> insert_older(socket, page)
      {:error, _} -> Pending.err(socket, "Couldn't load earlier messages, try again.")
    end
  end

  defp insert_older(socket, page) do
    {entries, socket} = one_per_command(g(page, :entries) || [], socket)
    entries = Timeline.merge(entries, Load.all_cards(socket), complete: g(page, :cursor) == nil, newest: false)
    {paired, socket} = pair(entries, shown(socket, entries), page)
    socket = paired |> Enum.reverse() |> Enum.reduce(socket, &stream_insert(&2, :entries, &1, at: 0))
    ThinkSum.ensure_all(entries)
    socket = assign(socket, cache_us: Model.cache_track(socket.assigns.cache_us, entries))
    lo = Model.card_lo(entries, g(page, :cursor))
    lo = if is_number(socket.assigns.card_lo) and is_number(lo), do: min(lo, socket.assigns.card_lo), else: lo
    # robustness 14: older pages stop once @max_dom entries were added, so the DOM stays bounded
    n = (socket.assigns[:older_n] || 0) + length(paired)
    more = g(page, :cursor) != nil and n < @max_dom
    assign(socket, cursor: g(page, :cursor), more: more, empty: false, card_lo: lo, older_n: n)
  end
end
