defmodule PoliankaWeb.LiveAuth do
  @moduledoc """
  on_mount for every live route: the same session key as PoliankaWeb.RequireLogin (`"user"`).
  Also logs each LiveView event (view, event, ms) with Logger metadata (spec §10).
  """
  import Phoenix.LiveView
  import Phoenix.Component, only: [assign: 3]
  require Logger

  def on_mount(:default, _params, session, socket) do
    case session["user"] do
      nil ->
        {:halt, redirect(socket, to: "/login")}

      user ->
        socket =
          socket
          |> assign(:current_user, user)
          |> attach_hook(:event_log, :handle_event, fn ev, _p, s ->
            Logger.info("live #{inspect(s.view)} event=#{ev}", route: inspect(s.view), event: ev)
            {:cont, s}
          end)

        # hub_view_cookie: expired → login; otherwise every write event is refused
        if PoliankaWeb.ViewOnly.view?(session), do: PoliankaWeb.ViewOnly.mount(session, socket), else: {:cont, socket}
    end
  end
end
