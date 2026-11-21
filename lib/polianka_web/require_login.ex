defmodule PoliankaWeb.RequireLogin do
  @moduledoc "Every browser route needs a logged-in session; otherwise redirect to /login."
  import Plug.Conn

  def init(o), do: o

  def call(conn, _) do
    cond do
      get_session(conn, :user) ->
        conn

      # Throwaway screenshot nodes only (POLIANKA_AUTOLOGIN=1, never on 8452).
      user = Application.get_env(:polianka, :autologin) ->
        put_session(conn, :user, user)

      true ->
        conn |> Phoenix.Controller.redirect(to: "/login") |> halt()
    end
  end
end
