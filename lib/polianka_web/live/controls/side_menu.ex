defmodule PoliankaWeb.Controls.SideMenu do
  @moduledoc """
  Host for the sidebar session ⋯ menu (and right-click / long-press on a sidebar session row).
  Mounted once by `PoliankaWeb.Layouts.app` as `id="side-smenu"`; a row's ⋯ pushes
  `open` with `id` to it, which loads the node and shows `PoliankaWeb.Controls.SessionMenu`.
  A topic row's ⋯ pushes `open_topic` instead, which shows the topic's "Where to" sentence
  (saved per topic through `PoliankaWeb.SidebarPrefs.set_note/2`; blank removes it).
  Works on every live page, since it does not need the host LiveView to handle anything.
  """
  use Phoenix.LiveComponent
  alias Phoenix.LiveView.JS
  alias PoliankaWeb.Components.Data

  @impl true
  def mount(socket), do: {:ok, assign(socket, node: nil, topic: nil, error: nil, n: 0)}

  @impl true
  def update(assigns, socket), do: {:ok, assign(socket, Map.take(assigns, [:id]))}

  @impl true
  def handle_event("open", %{"id" => id} = p, socket) do
    case Data.read(:node, [id]) do
      {:ok, node} ->
        node = Map.new(node, fn {k, v} -> {to_string(k), v} end)
        node = Map.put_new(node, "topic", node["topic_id"])
        # the sidebar topic row opens its manager: show the root items even if the row lacks is_root
        node = if p["root"] in [true, "true"], do: Map.put(node, "is_root", true), else: node
        # a fresh child id per open so the menu's own state (show/completing) starts clean
        {:noreply, assign(socket, node: node, topic: nil, n: socket.assigns.n + 1)}

      _ ->
        {:noreply, assign(socket, node: nil)}
    end
  end

  def handle_event("open_topic", %{"tid" => tid} = p, socket) do
    tid = to_string(tid)
    note = PoliankaWeb.SidebarPrefs.topic_view(PoliankaWeb.SidebarPrefs.get(), tid).note || ""
    topic = %{id: tid, name: to_string(p["name"] || ""), note: note}
    {:noreply, assign(socket, node: nil, topic: topic, error: nil)}
  end

  def handle_event("save_where", %{"text" => text}, %{assigns: %{topic: %{id: tid}}} = socket) do
    case PoliankaWeb.SidebarPrefs.set_note(tid, text) do
      {:error, _} -> {:noreply, assign(socket, error: "Could not save; try again")}
      _prefs -> {:noreply, assign(socket, topic: nil, error: nil)}
    end
  end

  def handle_event("save_where", _p, socket), do: {:noreply, assign(socket, topic: nil, error: nil)}

  def handle_event("close_topic", _p, socket), do: {:noreply, assign(socket, topic: nil, error: nil)}

  def handle_event("close", _p, socket), do: {:noreply, assign(socket, node: nil)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.live_component :if={@node} module={PoliankaWeb.Controls.SessionMenu} id={"#{@id}-m#{@n}"} node={@node} actions={PoliankaWeb.HomeLive.Pages.actions_mod()}
        on_close={JS.push("close", target: @myself)} />
      <dialog :if={@topic} class="cdlg smenu where" id={"#{@id}-where"} open data-autoshow phx-hook="AutoModal"
        phx-window-keydown={JS.push("close_topic", target: @myself)} phx-key="Escape" aria-labelledby={"#{@id}-wh"}>
        <div class="cdlg-body">
          <h2 id={"#{@id}-wh"}>{@topic.name}</h2>
          <form class="where-f" phx-submit="save_where" phx-target={@myself}>
            <label for={"#{@id}-where-in"} class="small muted">Where to</label>
            <input id={"#{@id}-where-in"} name="text" type="text" value={@topic.note} maxlength="140" autocomplete="off"
              placeholder="One sentence; blank removes it" autofocus />
            <div :if={@error} class="warn">{@error}</div>
            <div class="cdlg-acts">
              <button type="button" class="btn ghost" phx-click={JS.push("close_topic", target: @myself)}>Close</button>
              <button type="submit" class="btn">Save</button>
            </div>
          </form>
        </div>
      </dialog>
    </div>
    """
  end
end
