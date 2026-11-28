defmodule PoliankaWeb.ActivityLive do
  @moduledoc """
  /activity : where her time went. The Paths chart for one day at a time and, below it, the Rhythm notes. Both are
  drawn in the browser by `priv/static/attention.js` from the JSON in the `data-payload` of `#attn-activity`, in the browser's own time
  zone, so the page itself only supplies the record (`PoliankaWeb.Attention.Activity.payload/1`).
  """
  use Phoenix.LiveView
  on_mount {PoliankaWeb.LiveDefaults, [:side, :cur_topic]}
  alias PoliankaWeb.Attention.{Activity, Nav, Needs}

  @impl true
  def mount(_p, _s, socket) do
    data = socket.assigns.side |> Activity.payload() |> Activity.json()
    {:ok, assign(socket, page_title: "Activity", data: data, count: Needs.count())}
  end

  @impl true
  def handle_info(_, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <PoliankaWeb.Layouts.app side={@side} cur_topic={@cur_topic} mainclass="attn-main">
      <div class="attn" id="attn-activity-page">
        <Nav.bar active={:activity} needs={@count} />
        <div id="attn-activity" phx-update="ignore" data-payload={@data}></div>
      </div>
    </PoliankaWeb.Layouts.app>
    """
  end
end
