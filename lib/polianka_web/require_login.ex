defmodule PoliankaWeb.RequireLogin do
  @moduledoc "Every browser route needs a logged-in session; otherwise redirect to /login."
  import Plug.Conn

  def init(o), do: o

  def call(conn, _) do
    cond do
      get_session(conn, :user) && PoliankaWeb.Account.valid?(get_session(conn, :live_socket_id)) ->
        conn

      # signed out elsewhere (Settings → Sign out everywhere): the cookie's login id was revoked
      get_session(conn, :user) && !Application.get_env(:polianka, :autologin) ->
        conn |> configure_session(drop: true) |> Phoenix.Controller.redirect(to: "/login") |> halt()

      # Throwaway screenshot nodes only (POLIANKA_AUTOLOGIN=1, never on 8452).
      user = Application.get_env(:polianka, :autologin) ->
        put_session(conn, :user, user)

      true ->
        conn |> Phoenix.Controller.redirect(to: "/login") |> halt()
    end
  end
end
