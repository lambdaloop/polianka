defmodule PoliankaWeb.HomeLive do
  @moduledoc "/ : overview. Topics needing attention first, then the rest (port of home.html/_home_main.html)."
  use Phoenix.LiveView
  import PoliankaWeb.HomeLive.Pages, only: [g: 2, ago: 1]
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Pages.subscribe("topics")
    {:ok, socket |> assign(:page_title, "polianka") |> assign(:load_error, nil) |> load()}
  end

  defp load(socket) do
    socket = Pages.assign_read(socket, :topics, :topics, [], [])
    topics = Enum.reject(socket.assigns.topics, &g(&1, :archived))
    {need, rest} = Enum.split_with(topics, &attention?/1)
    assign(socket, need: need, rest: rest)
  end

  defp attention?(t) do
    case g(t, :attention) do
      n when is_integer(n) -> n > 0
      l when is_list(l) -> l != []
      m when is_map(m) -> map_size(m) > 0
      b -> b in [true, "true"]
    end
  end

  def attention_label(t) do
    case g(t, :attention) do
      n when is_integer(n) and n > 0 -> "#{n} waiting"
      l when is_list(l) and l != [] -> "#{length(l)} waiting"
      _ -> "needs you"
    end
  end

  @impl true
  def handle_info({:events, _}, socket), do: {:noreply, load(socket)}
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="home-main" id="home">
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <section class="ht-sec" :if={@need != []} id="needs-you">
        <h2 class="ht-h">Needs you</h2>
        <div class="ht-node ht-topic hot" :for={t <- @need} data-key={g(t, :id)}>
          <div class="ht-row">
            <a class="ht-lbl" href={"/t/#{g(t, :id)}"}><span class="ht-name">{g(t, :title) || g(t, :slug)}</span></a>
            <span class="chip hold">{attention_label(t)}</span>
            <time class="ht-age" title={g(t, :updated_at)}>{ago(g(t, :updated_at))}</time>
          </div>
        </div>
      </section>
      <section class="ht-sec" id="topics">
        <h2 class="ht-h">Topics</h2>
        <div class="ht-node ht-topic" :for={t <- @rest} data-key={g(t, :id)}>
          <div class="ht-row">
            <a class="ht-lbl" href={"/t/#{g(t, :id)}"}><span class="ht-name">{g(t, :title) || g(t, :slug)}</span></a>
            <time class="ht-age" title={g(t, :updated_at)}>{ago(g(t, :updated_at))}</time>
          </div>
        </div>
        <p :if={@need == [] and @rest == []} class="muted">No topics yet.</p>
      </section>
    </div>
    """
  end
end
