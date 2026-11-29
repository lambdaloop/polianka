defmodule PoliankaWeb.PagesA.Common do
  @moduledoc "Shared bits for the lane A pages (build, policies, audit, sandbox): load, run an action, result text."
  import Phoenix.Component, only: [assign: 3]
  alias PoliankaWeb.HomeLive.Pages

  def mount(params, session, socket, title, loader) do
    tid = Pages.param(params, session, "tid")
    if Phoenix.LiveView.connected?(socket), do: Pages.subscribe("topic:" <> tid)

    socket
    |> assign(:tid, tid)
    |> assign(:load_error, nil)
    |> assign(:flash_msg, nil)
    |> assign(:page_title, title)
    |> assign(:loader, loader)
    |> load()
  end

  @doc "Run the page's read (PoliankaWeb.Read.PagesA.<loader>/1) into :data."
  def load(socket) do
    case PoliankaWeb.Read.PagesA |> apply(socket.assigns.loader, [socket.assigns.tid]) do
      {:ok, d} -> socket |> assign(:data, d) |> assign(:load_error, nil)
      {:error, e} -> socket |> assign(:data, Map.get(socket.assigns, :data)) |> assign(:load_error, Pages.format_err(e))
    end
  end

  @doc "Run an action; `ok` text on success, else a failure line. Reloads."
  def act(socket, ok, f) do
    msg =
      case safe(f) do
        {:ok, _} -> ok
        {:error, e} -> "Failed: " <> err(e)
        other -> "Failed: " <> inspect(other)
      end

    socket |> assign(:flash_msg, msg) |> load()
  end

  defp safe(f) do
    f.()
  rescue
    e -> {:error, Exception.message(e)}
  catch
    _, why -> {:error, why}
  end

  def err(:not_supported), do: "no undo for this row"
  def err(:already_undone), do: "already undone"
  def err({:bad_arg, m}), do: m
  def err(e), do: Pages.format_err(e)

  # a view-only viewer gets the stand-in module whose every write answers "read-only view"
  def actions, do: PoliankaWeb.ViewOnly.actions_mod(Polianka.Config.get(:test_pages_a_actions))
end
