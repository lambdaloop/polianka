defmodule PoliankaWeb.ArchiveLive do
  @moduledoc "/archive : archived topics with Restore (port of hub archive list)."
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  import PoliankaWeb.HomeLive.Pages, only: [ago: 1]
  import PoliankaWeb.Components.Data, only: [g: 2]
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def mount(_p, _s, socket), do: {:ok, socket |> assign(flash_msg: nil, page_title: "Archive") |> load()}

  defp load(s), do: Pages.assign_read(s, :topics, :archived_topics, [], [])

  @impl true
  def handle_event("restore", %{"tid" => tid}, s) do
    msg =
      case Pages.action(:unarchive_topic, [tid, []]) do
        {:ok, _} -> "Restored."
        {:error, m} -> Pages.format_err(m)
      end

    {:noreply, s |> assign(:flash_msg, msg) |> load()}
  end

  @impl true
  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic}>
    <div id="archive">
      <div class="page-head"><div><h1>Archived topics</h1></div></div>
      <p :if={assigns[:load_error]} class="banner small" id="load-error">{assigns[:load_error]}</p>
      <p :if={@flash_msg} class="small" id="flash-msg">{@flash_msg}</p>
      <div :for={t <- @topics} class="card" id={"t-#{g(t, :id)}"}>
        <a href={"/t/#{g(t, :id)}/overview"}><strong>{g(t, :title) || g(t, :name)}</strong></a>
        <span class="small muted">{g(t, :name)} · {ago(g(t, :updated_at))}</span>
        <button class="btn" phx-click="restore" phx-value-tid={g(t, :id)} id={"restore-#{g(t, :id)}"}>Restore</button>
      </div>
      <p :if={@topics == []} class="muted">No archived topics.</p>
    </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
