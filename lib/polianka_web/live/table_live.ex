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

    {:ok, assign(socket, page_title: "Table", user: user, places: TableLayout.get(user), own: %{}, pics_at: nil)}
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
  def handle_async(:pics, {:ok, own}, socket) when is_map(own), do: {:noreply, assign(socket, :own, own)}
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

  # Each session's picture: the figure of its newest claim, else the one it set with hub_picture.
  defp read_pics(tids) do
    for tid <- tids, reduce: %{} do
      acc ->
        own = View.own_pics(rows(tid, "session_cards"))
        figs = View.figure_pics(rows(tid, "results"), rows(tid, "attachments"))
        acc |> Map.merge(own) |> Map.merge(figs)
    end
  end

  defp rows(tid, tb) do
    case Pages.read(:table, [tid, tb]) do
      {:ok, rows} when is_list(rows) -> rows
      _ -> []
    end
  end

  defp model(%{assigns: a}), do: View.build(a.side || [], prefs(a.side), a.places, own: a.own)

  defp prefs([t | _]), do: t[:prefs] || SidebarPrefs.empty()
  defp prefs(_), do: SidebarPrefs.empty()

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :m, View.build(assigns.side || [], prefs(assigns.side), assigns.places, own: assigns.own))

    ~H"""
    <link rel="stylesheet" href={PoliankaWeb.Assets.url("table.css")} />
    <div id="tbl" class="tbl" phx-hook="TableCam" phx-mounted={JS.ignore_attributes(["class"])}>
      <div id="tbl-world" class="tbl-world" phx-mounted={JS.ignore_attributes(["style"])}>
        <svg id="tbl-strings" class="tbl-strings" phx-update="ignore"></svg>
        <.note :for={n <- @m.notes} n={n} />
        <.card :for={c <- @m.cards} c={c} />
      </div>
      <.chrome notes={@m.notes} />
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
      style={"left:#{@c.x}px;top:#{@c.y}px;--c:#{@c.color}"}
      phx-mounted={JS.ignore_attributes(["style", "class"])}
    >
      <div :if={@c.pic} class="tpic" style={"background-image:url('#{@c.pic}')"}></div>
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
        <.link navigate={@c.href} class="tgo">Open session →</.link>
      </div>
    </div>
    """
  end

  # the top bar (Table | Sessions), the find box and the dock
  attr :notes, :list, required: true

  defp chrome(assigns) do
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
    <div id="tbl-dock" class="tdock">
      <button type="button" class="tb" data-act="find" aria-label="Find">
        <svg viewBox="0 0 24 24" width="24" height="24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><circle cx="10.5" cy="10.5" r="6.5" /><path d="M15.5 15.5L21 21" /></svg>
      </button>
      <button type="button" class="tb" data-act="in" aria-label="Zoom in">+</button>
      <button type="button" class="tb" data-act="out" aria-label="Zoom out">−</button>
      <button type="button" class="tb" data-act="fit" aria-label="Fit everything">◎</button>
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

  defp open_word(1), do: "1 open session"
  defp open_word(n), do: "#{n} open sessions"
end
