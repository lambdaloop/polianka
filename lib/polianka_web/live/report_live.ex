defmodule PoliankaWeb.ReportLive do
  @moduledoc "/n/:nid/report : the session's living report (port of report.html/_report_body.html)."
  use Phoenix.LiveView
  import PoliankaWeb.HomeLive.Pages, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(params, session, socket) do
    nid = Pages.param(params, session, "nid")
    socket =
      socket
      |> assign(nid: nid, load_error: nil)
      |> Pages.assign_read(:node, :node, [nid], %{})
      |> Pages.assign_read(:report, :report, [nid], nil)

    tid = g(socket.assigns.node, :topic)
    if connected?(socket) && tid, do: Pages.subscribe("topic:" <> tid)
    {:ok, assign(socket, :page_title, "#{g(socket.assigns.node, :name) || nid} · report")}
  end

  @impl true
  def handle_info({:events, _}, socket),
    do: {:noreply, Pages.assign_read(socket, :report, :report, [socket.assigns.nid], socket.assigns.report)}

  def handle_info(_, socket), do: {:noreply, socket}

  # Read.report/1 is %{report: row | nil, blocks: [row]}; a flat map is accepted too.
  defp rep(r), do: if(is_map(r) and Map.has_key?(r, :report), do: r.report, else: r)

  defp block_text(b) do
    case g(b, :text) || g(b, :body) || g(b, :md) || g(b, :gist) do
      m when is_map(m) -> g(m, :text) || g(m, :md) || inspect(m)
      v -> v
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={assigns[:side]} cur_topic={assigns[:cur_topic] || assigns[:tid]}>
    <div class="rp-wrap reportmain" id="rp" data-node={@nid} data-rev={g(rep(@report), :rev) || 0}>
      <article class="rp-doc" aria-label="Report">
        <nav class="rp-nav small" aria-label="Report navigation">
          <a :if={g(@node, :topic)} href={"/t/#{g(@node, :topic)}"}>← Topic</a>
          <span class="grow"></span><a href={"/n/#{@nid}"}>transcript</a>
        </nav>
        <p :if={@load_error} class="banner small" id="load-error">{@load_error}</p>
        <h1>{g(rep(@report), :title) || g(@node, :title) || g(@node, :name) || @nid}</h1>
        <p :if={g(rep(@report), :summary)} class="rp-sum">{g(rep(@report), :summary)}</p>
        <section :for={b <- g(@report, :blocks) || []} class="rp-block" id={"rb-#{g(b, :id) || g(b, :block_id)}"}>
          <h3 :if={g(b, :title)}>{g(b, :title)}</h3>
          <div class="rp-text">{block_text(b)}</div>
        </section>
        <p :if={is_nil(rep(@report)) and (g(@report, :blocks) || []) == []} class="muted">This session hasn't written a report yet.</p>
      </article>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
