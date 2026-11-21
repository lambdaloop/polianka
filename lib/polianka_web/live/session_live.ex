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
  import PoliankaWeb.SessionLive.Components
  alias PoliankaWeb.Components.Data
  import Data, only: [g: 2]

  @page 100
  @max_dom 1000

  @impl true
  def mount(%{"nid" => nid}, _session, socket) do
    socket =
      socket
      |> assign(nid: nid, node: nil, error: nil, cursor: nil, more: false, empty: true,
        pending: [], partial: nil, asks: [], menu_open: false, send_error: nil, page_title: "polianka")
      |> stream_configure(:entries, dom_id: &entry_dom_id/1)
      |> stream(:entries, [])

    socket =
      case Data.read(:node, [nid]) do
        {:ok, node} ->
          if connected?(socket) do
            Phoenix.PubSub.subscribe(Polianka.PubSub, "node:" <> nid)
            if tid = topic_id(node), do: Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> tid)
          end

          socket
          |> assign(node: node, page_title: "#{g(node, :name) || nid} · polianka")
          |> load_latest()
          |> load_asks()

        {:error, reason} ->
          assign(socket, error: reason)
      end

    {:ok, socket}
  end

  defp topic_id(node) do
    case g(node, :topic) do
      %{} = t -> to_string(g(t, :id))
      nil -> nil
      t -> to_string(t)
    end
  end

  defp topic_name(node) do
    case g(node, :topic) do
      %{} = t -> g(t, :title) || g(t, :name) || g(t, :id)
      _ -> g(node, :topic_name) || g(node, :topic)
    end
  end

  defp load_latest(socket) do
    case Data.read(:transcript, [socket.assigns.nid, [before: nil, limit: @page]]) do
      {:ok, page} ->
        entries = g(page, :entries) || []
        socket = Enum.reduce(entries, socket, &stream_insert(&2, :entries, &1, limit: -@max_dom))
        first? = socket.assigns.cursor == nil and socket.assigns.empty

        socket
        |> assign(empty: socket.assigns.empty and entries == [])
        |> then(fn s -> if first?, do: assign(s, cursor: g(page, :cursor), more: g(page, :cursor) != nil), else: s end)
        |> clear_pending(entries)

      {:error, _} ->
        assign(socket, tx_error: true)
    end
  end

  defp load_asks(socket) do
    case Data.read(:open_asks, [socket.assigns.nid]) do
      {:ok, asks} when is_list(asks) -> assign(socket, asks: asks)
      _ -> socket
    end
  end

  defp clear_pending(socket, entries) do
    users = for e <- entries, to_string(g(e, :kind)) == "user", do: {g(e, :idem), String.trim(to_string(g(e, :text)))}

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
        socket = entries |> Enum.reverse() |> Enum.reduce(socket, &stream_insert(&2, :entries, &1, at: 0))
        {:noreply, assign(socket, cursor: g(page, :cursor), more: g(page, :cursor) != nil, empty: false)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Couldn't load earlier messages, try again.")}
    end
  end

  def handle_event("send", p, socket) do
    text = to_string(p["text"] || "")
    idem = present(p["idem"]) || "web-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    mode = case p["as"] do "steer" -> :steer; "follow_up" -> :follow_up; _ -> :send end

    cond do
      String.trim(text) == "" ->
        {:noreply, assign(socket, send_error: "Nothing to send: type a message.")}

      Enum.any?(socket.assigns.pending, &(&1.idem == idem)) ->
        {:noreply, socket}

      true ->
        case Data.act(:send, [socket.assigns.nid, text, [mode: mode, idem: idem]]) do
          {:ok, _cmd} ->
            {:noreply,
             socket
             |> assign(send_error: nil, pending: socket.assigns.pending ++ [%{idem: idem, text: text, mode: mode}])
             |> push_event("sent", %{nid: socket.assigns.nid, idem: idem})}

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

  def handle_event("answer", %{"ask" => aid, "answer" => ans}, socket) do
    ans = String.trim(ans)

    if ans == "" do
      {:noreply, socket}
    else
      idem = "ask:" <> aid <> ":" <> Base.url_encode64(:crypto.hash(:sha256, ans), padding: false)

      case Data.act(:answer_ask, [aid, ans, [idem: idem]]) do
        {:ok, _} ->
          asks = Enum.map(socket.assigns.asks, &if(to_string(g(&1, :id)) == aid, do: Map.put(&1, :status, "answered"), else: &1))
          {:noreply, assign(socket, asks: asks)}

        {:error, r} ->
          {:noreply, put_flash(socket, :error, "Answer not sent (#{fmt(r)}).")}
      end
    end
  end

  def handle_event("menu", _p, socket), do: {:noreply, assign(socket, menu_open: !socket.assigns.menu_open)}
  def handle_event("dismiss_error", _p, socket), do: {:noreply, assign(socket, send_error: nil)}

  @impl true
  def handle_info({:events, evs}, socket), do: {:noreply, on_events(socket, evs)}
  def handle_info({:topic_events, _tid, evs}, socket), do: {:noreply, on_events(socket, evs)}

  def handle_info({:stream, %{} = d}, socket) do
    text = g(d, :text)
    partial = if g(d, :kind) in [:end, "end", :done, "done"], do: nil, else: (socket.assigns.partial || "") <> to_string(text || "")
    {:noreply, assign(socket, partial: partial)}
  end

  def handle_info({:control_done, _op, _nid}, socket), do: {:noreply, refresh_node(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  defp on_events(socket, evs) do
    nid = socket.assigns.nid
    mine = Enum.filter(List.wrap(evs), fn e -> n = g(e, :node) || g(e, :nid); n == nil or to_string(n) == nid end)

    if mine == [] do
      socket
    else
      socket |> assign(partial: nil) |> refresh_node() |> load_latest() |> load_asks()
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
    <PoliankaWeb.Layouts.app mainclass="sessmain">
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
        tname: topic_name(assigns.node),
        mp: controls_mod(PoliankaWeb.Controls.ModelPicker),
        sm: controls_mod(PoliankaWeb.Controls.SessionMenu),
        read: Data.read_mod(),
        actions: Data.actions_mod()
      )

    ~H"""
    <PoliankaWeb.Layouts.app mainclass="sessmain">
      <:crumbs><a href={"/t/#{@tid}"}>{@tname}</a><span class="sep">›</span>{g(@s, :name)}</:crumbs>
      <div class="shead-wrap">
        <div class="crumb hide-phone"><a href={"/t/#{@tid}"}>{@tname}</a><span class="sep">›</span></div>
        <div class="shead" id={"status-#{@nid}"}>
          <div class="sh-main">
            <h1 class="who">{g(@s, :name) || @nid}</h1>
            <span class={"pill p-#{g(@s, :status)}"}>{g(@s, :display_status) || g(@s, :status)}</span>
            <span :if={g(@s, :mode)} class="chip mode">{g(@s, :mode)}</span>
            <span :if={g(@s, :cost) || g(@s, :cost_usd)} class="chip muted">${:erlang.float_to_binary((g(@s, :cost) || g(@s, :cost_usd)) * 1.0, decimals: 2)}</span>
            <button type="button" class="btn ghost icon-btn" phx-click="menu" aria-label="Session menu" title="More">⋯</button>
          </div>
        </div>
      </div>
      <%!-- L3b slot: session menu (resume / kill / reopen / complete) --%>
      <.live_component :if={@sm && @menu_open} module={@sm} id="smenu" node={@s} show={true}
        actions={@actions} notify={self()} on_close={Phoenix.LiveView.JS.push("menu")} />
      <div class="session-grid" id={"sg-#{@nid}"} data-pane="chat">
        <div class="tx" data-transcript-node={@nid}>
          <div :if={@more} class="tx-more" style="text-align:center">
            <button class="btn sm" phx-click="load_older">Load earlier messages</button>
          </div>
          <div id={"transcript-#{@nid}"} aria-live="polite" phx-update="stream">
            <.entry :for={{id, e} <- @streams.entries} id={id} e={e} />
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
          <div id={"asks-#{@nid}"} class="node-needs">
            <.ask_card :for={a <- @asks} a={a} />
          </div>
          <div class="composer">
            <form id={"composer-#{@nid}"} phx-submit="send" phx-hook="Draft" data-draft={"draft:#{@nid}"}>
              <input type="hidden" name="idem" value="" data-idem />
              <div class="box">
                <label class="sr-only" for={"msg-#{@nid}"}>Message {g(@s, :name)}</label>
                <textarea id={"msg-#{@nid}"} name="text" rows="1" phx-update="ignore" data-submit data-grow
                  placeholder={"Message #{g(@s, :name)}…"}></textarea>
                <div class="bar">
                  <%!-- L3b slot: model + thinking picker --%>
                  <.live_component :if={@mp} module={@mp} id={"mp-#{@nid}"} node={@s} read={@read} actions={@actions} />
                  <span :if={!@mp} class="chip model" id={"msum-#{@nid}"}>{g(@s, :model)} · {g(@s, :thinking) || "?"}</span>
                  <.composer_mode s={@s} />
                </div>
              </div>
              <p :if={@send_error} class="banner danger small" id={"senderr-#{@nid}"} phx-click="dismiss_error">{@send_error}</p>
            </form>
          </div>
        </div>
      </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
