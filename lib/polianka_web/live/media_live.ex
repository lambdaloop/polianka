defmodule PoliankaWeb.MediaLive do
  @moduledoc """
  /t/:tid/media : artifacts (port of artifacts.html). Uses Read.media/1 when L3d provides it,
  otherwise falls back to the attachments listed on results.
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic, :tid]}
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(params, session, socket) do
    tid = Pages.param(params, session, "tid")
    socket = assign(socket, tid: tid, load_error: nil, page_title: "Media")
    mod = Pages.read_mod()
    Code.ensure_loaded(mod)

    socket =
      if function_exported?(mod, :media, 1) do
        Pages.assign_read(socket, :items, :media, [tid], [])
      else
        socket = Pages.assign_read(socket, :results, :results, [tid], [])
        items = Enum.flat_map(socket.assigns.results, &(g(&1, :artifacts) || g(&1, :attachments) || []))
        assign(socket, :items, items)
      end

    {:ok, socket}
  end

  defp href(a), do: g(a, :url) || "/blob/#{g(a, :sha) || g(a, :hash)}"
  defp thumb(a), do: if(String.starts_with?(href(a), "/blob/"), do: href(a) <> "/d/thumb480", else: href(a))
  defp image?(a), do: String.starts_with?(to_string(g(a, :mime)), "image/")

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic || @tid}>
    <div id="media">
      <div class="crumbs"><a href={"/t/#{@tid}"}>topic</a> › media</div>
      <h1>Media</h1>
      <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
      <div class="media-grid">
        <figure :for={a <- @items} class="card media-item">
          <a href={href(a)}><img :if={image?(a)} src={thumb(a)} alt={g(a, :name)} loading="lazy" decoding="async" /><span :if={!image?(a)}>{g(a, :name)}</span></a>
          <figcaption class="small muted">{g(a, :name)}</figcaption>
        </figure>
      </div>
      <p :if={@items == []} class="muted">No artifacts yet.</p>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
