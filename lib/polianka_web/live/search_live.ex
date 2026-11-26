defmodule PoliankaWeb.SearchLive do
  @moduledoc "/search : full-text search over posts, results, notes, questions, reports and transcripts (port of search.html)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}

  @kinds [
    {"post", "Posts"},
    {"result", "Results"},
    {"ask", "Questions"},
    {"ledger", "Notes"},
    {"report", "Reports"},
    {"msg_user", "Your messages"},
    {"msg_agent", "Agent messages"},
    {"tool", "Tools"}
  ]

  def kind_filters, do: @kinds

  @impl true
  def mount(params, session, socket) do
    get = fn k -> (is_map(params) && params[k]) || session[k] end
    kinds = (get.("kinds") || "") |> String.split(",", trim: true)

    socket =
      socket
      |> assign(q: get.("q") || "", kinds: kinds, topic: get.("topic"), res: nil, error: nil, page_title: "Search")
      |> run()

    {:ok, socket}
  end

  @impl true
  def handle_event("search", %{"q" => q}, socket), do: {:noreply, socket |> assign(:q, String.trim(q)) |> run()}

  def handle_event("kind", %{"kind" => k}, socket) do
    kinds = if k in socket.assigns.kinds, do: List.delete(socket.assigns.kinds, k), else: socket.assigns.kinds ++ [k]
    {:noreply, socket |> assign(:kinds, kinds) |> run()}
  end

  def handle_event("all-kinds", _, socket), do: {:noreply, socket |> assign(:kinds, []) |> run()}

  defp run(%{assigns: %{q: ""}} = socket), do: assign(socket, res: nil, error: nil)

  defp run(socket) do
    a = socket.assigns

    case Polianka.Search.search(a.q, kinds: a.kinds, topic: a.topic, limit: 50, timeout: 5_000) do
      {:ok, res} -> assign(socket, res: res, error: nil)
      {:error, :timeout} -> assign(socket, res: nil, error: "Search is taking too long, try again.")
      {:error, _} -> assign(socket, res: nil, error: "Search is not available right now.")
    end
  end

  @doc "Snippet with ⟦…⟧ markers as [{:text, s} | {:mark, s}] segments (escaped by HEEx)."
  def segments(nil), do: []

  def segments(s) do
    ~r/⟦(.*?)⟧/us
    |> Regex.split(s, include_captures: true, trim: true)
    |> Enum.map(fn seg ->
      case Regex.run(~r/^⟦(.*)⟧$/us, seg) do
        [_, inner] -> {:mark, inner}
        _ -> {:text, seg}
      end
    end)
  end

  def kind_label(k), do: String.replace(to_string(k), "_", " ")

  def ago(ts) when is_binary(ts) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} ->
        s = DateTime.diff(DateTime.utc_now(), dt)

        cond do
          s < 60 -> "just now"
          s < 3600 -> "#{div(s, 60)}m ago"
          s < 86_400 -> "#{div(s, 3600)}h ago"
          true -> "#{div(s, 86_400)}d ago"
        end

      _ ->
        ts
    end
  end

  def ago(_), do: ""

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :filters, @kinds)

    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@topic} mainclass="narrow">
    <div id="search">
      <h1>Search</h1>
      <form id="search-form" class="searchbig" role="search" phx-submit="search" action="/search" method="get">
        <label class="sr-only" for="q">Search</label>
        <input id="q" type="search" name="q" value={@q} placeholder="Posts, results, questions, ledger, transcripts…" autofocus={@q == ""} />
        <button class="btn primary">Search</button>
      </form>
      <div class="chips" id="kind-filters" style="margin:-8px 0 12px">
        <button type="button" class={["chip", @kinds == [] && "ok"]} phx-click="all-kinds" id="kind-all">All</button>
        <button :for={{k, label} <- @filters} type="button" id={"kind-#{k}"} class={["chip", k in @kinds && "ok"]} phx-click="kind" phx-value-kind={k}>{label}</button>
      </div>
      <details class="more" style="margin:0 0 16px"><summary>Search tips</summary><div class="small"><code>kind:result</code> only results · <code>by:me</code> things you wrote · <code>in:&lt;id&gt;</code> one topic or session · <code>"exact phrase"</code> · <code>-word</code> exclude</div></details>
      <p :if={@error} class="banner small" id="search-error">{@error}</p>
      <div :if={@res} class="section-title" id="search-total">{@res.total} result{if @res.total != 1, do: "s"}</div>
      <div :if={@res} id="search-hits">
        <a :for={h <- @res.hits} class="card hit" href={h.link} id={"hit-#{h.doc_id}"} style="display:block;color:inherit;text-decoration:none">
          <div class="meta"><span class="level">{kind_label(h.kind)}</span><span>{h.author}</span><span :if={h.status not in [nil, "active", "open"]} class="chip">{h.status}</span><span class="sep"></span><span>{ago(h.ts)}</span></div>
          <div class="take">{if h.title in [nil, ""], do: h.doc_id, else: h.title}</div>
          <div class="small muted"><%= for seg <- segments(h.snippet) do %><%= case seg do %><% {:mark, s} -> %><mark>{s}</mark><% {:text, s} -> %>{s}<% end %><% end %></div>
        </a>
      </div>
      <div :if={@res && @res.hits == []} class="empty" id="search-none"><div class="em-ico">🔎</div><div class="em-title">No matches for “{@q}”</div><p>Try fewer words, or search tips above.</p></div>
      <div :if={@q == ""} class="empty" id="search-empty"><div class="em-ico">🔎</div><div class="em-title">Search everything</div><p>Find a figure, a result, an old question or something a session said.</p></div>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
