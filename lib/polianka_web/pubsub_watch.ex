defmodule PoliankaWeb.PubSubWatch do
  @moduledoc """
  Reloads a connected LiveView page once the PubSub server is back after a restart.

  A page's subscriptions die with the PubSub server. `watch/1` (called from the `Sidebar` on_mount hook) monitors
  PubSub; once it is back, the page reloads itself on the same path. The remount resubscribes and refetches what
  it shows, so a page never stays stale after a PubSub restart.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, push_navigate: 2]

  @pubsub_retry_ms 200

  @doc "Monitor PubSub for a connected page and reload it on the same path once PubSub is back."
  def watch(socket) do
    socket
    |> attach_hook(:pubsub_path, :handle_params, &track_path/3)
    |> attach_hook(:pubsub_watch, :handle_info, &pubsub_watch/2)
    |> monitor_pubsub()
  end

  defp monitor_pubsub(socket) do
    case Process.whereis(Polianka.PubSub) do
      nil ->
        Process.send_after(self(), :pubsub_back, @pubsub_retry_ms)
        assign(socket, :pubsub_ref, nil)

      pid ->
        assign(socket, :pubsub_ref, Process.monitor(pid))
    end
  end

  defp track_path(_params, uri, socket) do
    %URI{path: path, query: query} = URI.parse(uri)
    path = (path || "/") <> if(query, do: "?" <> query, else: "")
    {:cont, assign(socket, :pubsub_path, path)}
  end

  @doc false
  def pubsub_watch({:DOWN, ref, :process, _pid, _why}, %{assigns: %{pubsub_ref: ref}} = socket)
      when is_reference(ref) do
    Process.send_after(self(), :pubsub_back, @pubsub_retry_ms)
    {:halt, assign(socket, :pubsub_ref, nil)}
  end

  def pubsub_watch(:pubsub_back, socket) do
    case Process.whereis(Polianka.PubSub) do
      nil ->
        Process.send_after(self(), :pubsub_back, @pubsub_retry_ms)
        {:halt, socket}

      pid ->
        socket = assign(socket, :pubsub_ref, Process.monitor(pid))
        {:halt, push_navigate(socket, to: socket.assigns[:pubsub_path] || "/")}
    end
  end

  def pubsub_watch(_msg, socket), do: {:cont, socket}
end
