defmodule PoliankaWeb.TableLive do
  @moduledoc """
  /table : the whole hub laid out on a wooden table. One note per topic (its sidebar picture, name and open-session
  count) and one card per open session, tied to its note by a dotted string in the topic's colour. Cards and notes
  are dragged anywhere (dragging a note brings its cards along) and stay where Lili left them, per user and on every
  device (`PoliankaWeb.TableLayout`). A tap opens a card or note in place; "Open session" goes to today's session page.

  The server renders every note and card (first paint, tests); priv/static/table.js (the `TableCam` hook) owns the
  camera, dragging, expansion, strings and the find box. Items keep the browser's `style`/`class` across patches; a
  server-side move (another device) arrives as new `data-x`/`data-y`.
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  # the open card's picture and "Newest claim" open the claim in the full-card popup
  on_mount PoliankaWeb.CardPop
  alias Phoenix.LiveView.JS
  alias PoliankaWeb.HomeLive.Pages
  alias PoliankaWeb.{SidebarPrefs, TableLayout}
  alias PoliankaWeb.TableLive.View

  @impl true
  def mount(_params, session, socket) do
    user = to_string((is_map(session) && session["user"]) || "human")

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Polianka.PubSub, TableLayout.topic())
      send(self(), :tbl_pics)
    end

    {:ok,
     assign(socket,
       page_title: "Table",
       user: user,
       places: TableLayout.get(user),
       own: %{},
       cards: %{},
       claims: %{},
       starts: %{},
       pics_at: nil
     )}
  end

  @impl true
  def handle_event("layout", %{"items" => items}, socket) when is_list(items) do
    keys = model(socket).keys

    if Enum.all?(items, &(is_map(&1) and MapSet.member?(keys, &1["id"]))) do
      case TableLayout.put(socket.assigns.user, items) do
        {:ok, places} -> {:reply, %{ok: true}, assign(socket, :places, places)}
        {:error, why} -> {:reply, %{ok: false, error: to_string(why)}, socket}
      end
    else
      {:reply, %{ok: false, error: "unknown_item"}, socket}
    end
  end

  def handle_event("layout", _, socket), do: {:reply, %{ok: false, error: "bad_item"}, socket}

  # Lili switches a choice the session made for her: one message to it, keyed on the choice and option
  def handle_event("pick", %{"sid" => sid, "cid" => cid, "opt" => opt}, socket)
      when is_binary(sid) and is_binary(cid) and is_binary(opt) do
    if MapSet.member?(model(socket).keys, "s:" <> sid) do
      case Pages.action(:pick_choice, [sid, cid, opt, []]) do
        {:ok, _} -> {:reply, %{ok: true}, socket |> assign(:pics_at, nil) |> load_pics()}
        {:error, why} -> {:reply, %{ok: false, error: inspect(why)}, socket}
      end
    else
      {:reply, %{ok: false, error: "unknown_item"}, socket}
    end
  end

  def handle_event("pick", _, socket), do: {:reply, %{ok: false, error: "bad_item"}, socket}

  @impl true
  def handle_info({:table_layout, user, places}, socket) do
    if user == socket.assigns.user, do: {:noreply, assign(socket, :places, places)}, else: {:noreply, socket}
  end

  # the sessions' own pictures (hub_picture) come from each topic's session_cards table, read off the render
  # path: once on connect and again when the sidebar model reloads (topic events), at most every @pics_ms
  def handle_info(:tbl_pics, socket), do: {:noreply, load_pics(socket)}
  def handle_info(:side_reload, socket), do: {:noreply, load_pics(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:pics, {:ok, %{own: own, cards: cards} = r}, socket),
    do:
      {:noreply,
       assign(socket, own: own, cards: cards, starts: Map.get(r, :starts, %{}), claims: Map.get(r, :claims, %{}))}

  def handle_async(:pics, _, socket), do: {:noreply, socket}

  @pics_ms 5_000

  defp load_pics(socket) do
    now = System.monotonic_time(:millisecond)
    tids = for t <- socket.assigns.side || [], t[:kind] == "topic", do: to_string(t.id)

    if tids == [] or (socket.assigns.pics_at && now - socket.assigns.pics_at < @pics_ms) do
      socket
    else
      socket |> assign(:pics_at, now) |> start_async(:pics, fn -> read_pics(tids) end)
    end
  end

  # Each session's picture (the figure of its newest claim, else the one it set with hub_picture) and its
  # session_cards row (approach, brief, choices, related, switches).
  defp read_pics(tids) do
    for tid <- tids, reduce: %{own: %{}, cards: %{}, starts: %{}, claims: %{}} do
      acc ->
        acc = put_starts(acc, tid, View.starts(rows(tid, "asks")))
        cards = rows(tid, "session_cards")
        own = View.own_pics(cards)
        {res, atts} = {rows(tid, "results"), rows(tid, "attachments")}
        figs = View.figure_pics(res, atts)
        by_sid = for r <- cards, is_map(r), is_binary(r["sid"]), into: %{}, do: {r["sid"], r}

        %{
          acc
          | own: acc.own |> Map.merge(own) |> Map.merge(figs),
            cards: Map.merge(acc.cards, by_sid),
            claims: Map.merge(acc.claims, View.card_claims(res, atts))
        }
    end
  end

  defp put_starts(acc, _tid, []), do: acc
  defp put_starts(acc, tid, l), do: %{acc | starts: Map.put(acc.starts, tid, l)}

  defp rows(tid, tb) do
    case Pages.read(:table, [tid, tb]) do
      {:ok, rows} when is_list(rows) -> rows
      _ -> []
    end
  end

  defp model(%{assigns: a}),
    do:
      View.build(a.side || [], prefs(a.side), a.places,
        own: a.own,
        cards: a.cards,
        starts: a.starts,
        claims: a[:claims] || %{}
      )

  defp prefs([t | _]), do: t[:prefs] || SidebarPrefs.empty()
  defp prefs(_), do: SidebarPrefs.empty()

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :m, model(%{assigns: assigns}))

    ~H"""
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("table.css")} />
    <div id="tbl" class="tbl" phx-hook="TableCam" phx-mounted={JS.ignore_attributes(["class"])}>
      <div id="tbl-world" class="tbl-world" phx-mounted={JS.ignore_attributes(["style"])}>
        <svg id="tbl-strings" class="tbl-strings" phx-update="ignore"></svg>
        <.note :for={n <- @m.notes} n={n} />
        <%= for c <- @m.cards do %>
          <.start :if={c[:start]} c={c} />
          <.card :if={!c[:start]} c={c} />
        <% end %>
      </div>
      <.chrome notes={@m.notes} />
      <PoliankaWeb.CardPop.popup cards={[]} pop={assigns[:card_pop]} extra={assigns[:card_extra]} />
    </div>
    """
  end

  attr :n, :map, required: true

  defp note(assigns) do
    ~H"""
    <div
      id={@n.key}
      class="tnote"
      data-x={@n.x}
      data-y={@n.y}
      data-q={View.q(@n)}
      style={"left:#{@n.x}px;top:#{@n.y}px;--c:#{@n.color}"}
      phx-mounted={JS.ignore_attributes(["style", "class"])}
    >
      <img src={@n.pic} alt="" width="110" height="110" draggable="false" />
      <b>{@n.name}</b>
      <span class="tcount">{open_word(@n.n_open)}</span>
      <div class="tmore">
        <p :if={@n.brief} class="tbrief">{@n.brief}</p>
        <div :if={@n.waiting != []} class="tk">Waiting on you</div>
        <div :if={@n.waiting != []} class="trel">
          <i :for={w <- @n.waiting} data-fly={w.key}>{w.name}</i>
        </div>
        <div :if={@n.n_open > 0} class="tall" data-show={@n.key}>Show its sessions</div>
        <.link :if={@n.manager} navigate={@n.manager} class="tgo">Open manager →</.link>
      </div>
    </div>
    """
  end

  attr :c, :map, required: true

  defp start(assigns) do
    ~H"""
    <div
      id={@c.key}
      class="tcard tstart"
      data-x={@c.x}
      data-y={@c.y}
      data-t={"t:" <> @c.tid}
      data-q={View.q(@c)}
      style={"left:#{@c.x}px;top:#{@c.y}px;--c:#{@c.color}"}
      phx-mounted={JS.ignore_attributes(["style", "class"])}
    >
      <div class="trow"><span class="tn">start {@c.name}?</span></div>
      <div class="tap">Waiting for your start card</div>
      <button type="button" class="tgo tstart-b" data-pop={@c.pop}>Start / Edit / Cancel…</button>
    </div>
    """
  end

  attr :c, :map, required: true

  defp card(assigns) do
    ~H"""
    <div
      id={@c.key}
      class="tcard"
      data-x={@c.x}
      data-y={@c.y}
      data-t={"t:" <> @c.tid}
      data-q={View.q(@c)}
      data-new={@c.new && "1"}
      data-own={@c.own && "1"}
      data-born={@c.born}
      data-knots={Enum.map_join(@c.d.knots, ",", &(&1.at || 0))}
      style={"left:#{@c.x}px;top:#{@c.y}px;--c:#{@c.color}"}
      phx-mounted={JS.ignore_attributes(["style", "class"])}
    >
      <div :if={@c.pic && !@c.claim} class="tpic" style={"background-image:url('#{@c.pic}')"}></div>
      <button :if={@c.pic && @c.claim} type="button" class="tpic tpic-b" style={"background-image:url('#{@c.pic}')"} phx-click="pop" phx-value-id={@c.claim} phx-value-t={@c.tid} aria-label="Open its claim"></button>
      <div class="trow">
        <span class={["ldot", "lk-#{@c.kind}", @c.hollow && "hollow"]}></span>
        <span class="tn">{@c.name}</span>
        <svg :if={@c.star} class="tstar" viewBox="0 0 24 24" aria-label="starred">
          <path d="M12 2.5l2.9 6.1 6.6.8-4.9 4.6 1.3 6.6L12 17.3 6.1 20.6l1.3-6.6L2.5 9.4l6.6-.8z" />
        </svg>
      </div>
      <div :if={@c.now} class="tap">{@c.now}</div>
      <div class="tmore">
        <div class="tk">State</div>
        <p>{@c.word}<span :if={@c.cost != ""}> · {@c.cost}</span></p>
        <div :if={@c.now} class="tk">Now</div>
        <p :if={@c.now}>{@c.now}</p>
        <.more c={@c} d={@c.d} />
        <button :if={@c.claim} type="button" class="tgo tclaim" phx-click="pop" phx-value-id={@c.claim} phx-value-t={@c.tid}>Newest claim ›</button>
        <.link navigate={@c.href} class="tgo">Open session →</.link>
      </div>
    </div>
    """
  end

  attr :c, :map, required: true
  attr :d, :map, required: true

  # the open card's session data: approach, brief, choices Lili can switch, changes, related sessions
  defp more(assigns) do
    ~H"""
    <div :for={{k, v} <- [{"Trying", @d.trying}, {"Next", @d.next}, {"Ruled out", @d.ruled_out}, {"Brief", @d.brief}]} :if={v}>
      <div class="tk">{k}</div>
      <p>{v}</p>
    </div>
    <div :if={@d.choices != []} class="tk">Choices made for you</div>
    <div :for={ch <- @d.choices} class="tchoice">
      <p>{ch.text}<span :if={ch.by_lili} class="tby"> · you picked</span></p>
      <div class="topts">
        <button
          :for={o <- ch.options}
          type="button"
          class={o == ch.chosen && "on"}
          phx-click="pick"
          phx-value-sid={@c.id}
          phx-value-cid={ch.cid}
          phx-value-opt={o}
        >
          {o}
        </button>
      </div>
      <p :if={ch.why} class="twhy">{ch.why}</p>
    </div>
    <div :if={@d.knots != []} class="tk">Approach changes</div>
    <p :for={k <- Enum.reverse(@d.knots)} class="tchg">
      <s :if={k.was}>{k.was}</s> → {k.now}<span :if={k.why} class="twhy"> · {k.why}</span><span :if={k.at} class="twhy"> · {ago(k.at)}</span>
    </p>
    <div :if={@d.changes != []} class="tk">Brief changes</div>
    <p :for={b <- Enum.take(@d.changes, 3)} class="tchg">
      <b>{b.by}</b> {b.now}<span :if={b.why} class="twhy"> · {b.why}</span>
    </p>
    <div :if={@d.related != []} class="tk">Related</div>
    <div :if={@d.related != []} class="trel">
      <i :for={r <- @d.related} data-fly={r.here && r.key}>{r.name}</i>
    </div>
    """
  end

  defp ago(ms) do
    m = div(max(System.system_time(:millisecond) - ms, 0), 60_000)

    cond do
      m < 60 -> "#{m} min ago"
      m < 2880 -> "#{div(m, 60)} h ago"
      true -> "#{div(m, 1440)} days ago"
    end
  end

  # the bars and the dock
  attr :notes, :list, required: true

  defp chrome(assigns) do
    ~H"""
    <.bars />
    <div id="tbl-dock" class="tdock">
      <button type="button" class="tb" data-act="find" aria-label="Find">
        <svg viewBox="0 0 24 24" width="24" height="24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><circle cx="10.5" cy="10.5" r="6.5" /><path d="M15.5 15.5L21 21" /></svg>
      </button>
      <button type="button" class="tb" data-act="in" aria-label="Zoom in">+</button>
      <button type="button" class="tb" data-act="out" aria-label="Zoom out">−</button>
      <button type="button" class="tb" data-act="fit" aria-label="Fit everything">◎</button>
      <button type="button" class="tb" data-act="time" aria-label="Time">⏱</button>
      <span class="tsep"></span>
      <div class="tpics">
        <img
          :for={n <- @notes}
          src={n.pic}
          alt={n.name}
          title={n.name}
          data-fly={n.key}
          style={"--c:#{n.color}"}
          width="40"
          height="40"
        />
      </div>
    </div>
    """
  end

  # the top bar (Table | Sessions), the find box and the time slider
  defp bars(assigns) do
    ~H"""
    <div class="ttop">
      <b>polianka</b>
      <nav class="tseg">
        <span class="on">Table</span>
        <.link navigate="/">Sessions</.link>
      </nav>
    </div>
    <div id="tbl-find" class="tfind" phx-update="ignore">
      <input id="tbl-fq" placeholder="find on the table" autocomplete="off" />
      <span id="tbl-fn"></span>
    </div>
    <div id="tbl-time" class="ttime" phx-update="ignore">
      <button type="button" id="tbl-play" aria-label="Play the last 7 days">▶</button>
      <input id="tbl-tr" type="range" min="-168" max="0" step="1" value="0" aria-label="Hours ago" />
      <span id="tbl-tn">now</span>
    </div>
    """
  end

  defp open_word(1), do: "1 open session"
  defp open_word(n), do: "#{n} open sessions"
end
