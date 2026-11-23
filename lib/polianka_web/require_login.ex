defmodule PoliankaWeb.RequireLogin do
  @moduledoc "Every browser route needs a logged-in session; otherwise redirect to /login."
  import Plug.Conn

  def init(o), do: o

  # view cookies (hub_view_cookie): PoliankaWeb.ViewOnly drops expired ones and refuses writes first
  def call(conn, o) do
    case PoliankaWeb.ViewOnly.call(conn, []) do
      %{halted: true} = c -> c
      c -> check(c, o)
    end
  end

  defp check(conn, _) do
    cond do
      get_session(conn, :user) && PoliankaWeb.Account.valid?(get_session(conn, :live_socket_id)) ->
        conn

      # signed out elsewhere (Settings → Sign out everywhere): the cookie's login id was revoked
      get_session(conn, :user) && !Application.get_env(:polianka, :autologin) ->
        conn |> configure_session(drop: true) |> deny()

      # Throwaway screenshot nodes only (POLIANKA_AUTOLOGIN=1, never on 8452).
      user = Application.get_env(:polianka, :autologin) ->
        put_session(conn, :user, user)

      true ->
        deny(conn)
    end
  end

  # API, JSON and metrics clients get a 401 instead of the login page redirect.
  defp deny(conn) do
    if api?(conn),
      do: conn |> put_resp_content_type("application/json") |> send_resp(401, ~s({"error":"login required"})) |> halt(),
      else: conn |> Phoenix.Controller.redirect(to: "/login") |> halt()
  end

  defp api?(%{request_path: p}), do: String.starts_with?(p, "/api/") or p == "/metrics" or String.ends_with?(p, ".json")
end
