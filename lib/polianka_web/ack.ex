defmodule PoliankaWeb.Ack do
  @moduledoc """
  Transient acknowledgements ("Kept.", "grant sent", "✓ now …", a `:flash_msg`) never stick.

  * LiveViews: `on_mount PoliankaWeb.Ack` (in the router's live_session) clears `@flash_msg` and the `:info`
    flash a few seconds after each new value renders. A newer value restarts the clock; errors stay.
  * LiveComponents: `Ack.later(socket, :key)` after setting a transient assign; `update/2` routes
    `%{ack_clear: _}` through `Ack.clear/3`, which resets the key only if it still holds the same value.

  The delay is `Application.get_env(:polianka, :ack_clear_ms, 5000)`.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView

  def ms, do: Application.get_env(:polianka, :ack_clear_ms, 5000)

  def on_mount(:default, _params, _session, socket) do
    socket =
      socket
      |> attach_hook(:ack_render, :after_render, &watch/1)
      |> attach_hook(:ack_info, :handle_info, &info/2)

    {:cont, socket}
  end

  defp watch(socket) do
    if connected?(socket) do
      arm(:flash_msg, socket.assigns[:flash_msg])
      arm(:info, Phoenix.Flash.get(socket.assigns[:flash] || %{}, :info))
    end

    socket
  end

  defp arm(key, val) do
    pk = {__MODULE__, key}

    cond do
      val in [nil, false, ""] -> Process.delete(pk)
      Process.get(pk) == val -> :ok
      true ->
        Process.put(pk, val)
        Process.send_after(self(), {:ack_clear, key, val}, ms())
    end
  end

  defp info({:ack_clear, :flash_msg, v}, socket) do
    Process.delete({__MODULE__, :flash_msg})
    {:halt, if(socket.assigns[:flash_msg] == v, do: assign(socket, :flash_msg, nil), else: socket)}
  end

  defp info({:ack_clear, :info, v}, socket) do
    Process.delete({__MODULE__, :info})
    {:halt, if(Phoenix.Flash.get(socket.assigns[:flash] || %{}, :info) == v, do: clear_flash(socket, :info), else: socket)}
  end

  defp info(_, socket), do: {:cont, socket}

  @doc "Component side: reset `key` to `reset` in `ms()` unless it changed meanwhile."
  def later(socket, key, reset \\ nil) do
    if connected?(socket) and socket.assigns[:myself] do
      send_update_after(self(), socket.assigns.myself, %{ack_clear: {key, socket.assigns[key], reset}}, ms())
    end

    socket
  end

  @doc "Component `update/2` helper for `%{ack_clear: {key, val, reset}}`."
  def clear(socket, {key, val, reset}) do
    if socket.assigns[key] == val, do: assign(socket, key, reset), else: socket
  end
end
