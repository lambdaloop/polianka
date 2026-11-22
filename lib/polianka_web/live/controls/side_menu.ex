defmodule PoliankaWeb.Controls.SideMenu do
  @moduledoc """
  Host for the sidebar session ⋯ menu (and right-click / long-press on a sidebar session row).
  Mounted once by `PoliankaWeb.Layouts.app` as `id="side-smenu"`; a row's ⋯ pushes
  `open` with `id` to it, which loads the node and shows `PoliankaWeb.Controls.SessionMenu`.
  Works on every live page, since it does not need the host LiveView to handle anything.
  """
  use Phoenix.LiveComponent
  alias Phoenix.LiveView.JS
  alias PoliankaWeb.Components.Data

  @impl true
  def mount(socket), do: {:ok, assign(socket, node: nil, n: 0)}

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
        {:noreply, assign(socket, node: node, n: socket.assigns.n + 1)}

      _ ->
        {:noreply, assign(socket, node: nil)}
    end
  end

  def handle_event("close", _p, socket), do: {:noreply, assign(socket, node: nil)}

  @impl true
  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.live_component :if={@node} module={PoliankaWeb.Controls.SessionMenu} id={"#{@id}-m#{@n}"} node={@node} actions={PoliankaWeb.HomeLive.Pages.actions_mod()}
        on_close={JS.push("close", target: @myself)} />
    </div>
    """
  end
end
