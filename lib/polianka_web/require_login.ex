defmodule PoliankaWeb.RequireLogin do
  @moduledoc "Every browser route needs a logged-in session; otherwise redirect to /login."
  import Plug.Conn

  def init(o), do: o

  def call(conn, _) do
    if get_session(conn, :user) do
      conn
    else
      conn |> Phoenix.Controller.redirect(to: "/login") |> halt()
    end
  end
end
