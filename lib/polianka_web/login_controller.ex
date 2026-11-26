defmodule PoliankaWeb.LoginController do
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn

  def new(conn, _), do: form(conn, nil)

  def create(conn, %{"username" => u, "password" => p}) do
    ip = PoliankaWeb.ClientIp.get(conn)
    key = {ip, String.downcase(String.trim(to_string(u)))}
    wait = PoliankaWeb.Account.retry_after(key)

    res = if wait > 0, do: {:limited, wait}, else: PoliankaWeb.Account.verify(u, p)

    case res do
      {:limited, wait} ->
        secs = div(wait + 999, 1000)

        conn
        |> put_resp_header("retry-after", Integer.to_string(secs))
        |> put_status(429)
        |> form("Too many failed sign-ins for this user from this address. Try again in #{secs} s.")

      {:ok, user} ->
        PoliankaWeb.Account.succeeded(key)
        # live_socket_id lets logout disconnect this login's open LiveView sockets
        sock_id = "login:" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

        PoliankaWeb.Account.record_login(user, sock_id, ip, conn |> get_req_header("user-agent") |> List.first())

        conn
        |> configure_session(renew: true)
        |> put_session(:user, user)
        |> put_session(:live_socket_id, sock_id)
        |> redirect(to: "/")

      :error ->
        PoliankaWeb.Account.failed(key)
        Process.sleep(1000)
        conn |> put_status(401) |> form("Wrong username or password.")
    end
  end

  def create(conn, _), do: form(conn, "Enter a username and a password.")

  def delete(conn, _) do
    if id = get_session(conn, :live_socket_id), do: PoliankaWeb.Account.revoke(get_session(conn, :user), id)
    conn |> configure_session(drop: true) |> redirect(to: "/login")
  end

  defp form(conn, err) do
    token = Plug.CSRFProtection.get_csrf_token()
    msg = if err, do: ~s(<p class="err">#{err}</p>), else: ""

    html(conn, """
    <!doctype html><html><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>polianka-elixir: sign in</title>
    <style>
      body{font-family:system-ui,sans-serif;max-width:22rem;margin:4rem auto;padding:0 1rem;color:#222}
      input{display:block;width:100%;box-sizing:border-box;margin:.3rem 0 .9rem;padding:.5rem;font-size:1rem}
      button{padding:.5rem 1.2rem;font-size:1rem} .err{color:#b00} .note{color:#666;font-size:.9rem}
    </style></head><body>
    <h1>polianka-elixir</h1>
    <p class="note">Same username and password as the live hub.</p>
    #{msg}
    <form method="post" action="/login">
      <input type="hidden" name="_csrf_token" value="#{token}">
      <label>Username<input name="username" autocomplete="username" value="lili"></label>
      <label>Password<input name="password" type="password" autocomplete="current-password" autofocus></label>
      <button type="submit">Sign in</button>
    </form>
    </body></html>
    """)
  end
end
