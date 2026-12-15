defmodule PoliankaWeb.LoginController do
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn

  alias PoliankaWeb.Account

  def new(conn, _), do: form(conn, nil)

  # the first account of a fresh hub: needs the one-time token from <data_dir>/setup_token
  def create(conn, %{"setup" => "1"} = params), do: create_first(conn, params)

  def create(conn, %{"username" => u, "password" => p}) do
    ip = PoliankaWeb.ClientIp.get(conn)
    key = {ip, String.downcase(String.trim(to_string(u)))}
    wait = PoliankaWeb.Account.retry_after(key)

    res = if wait > 0, do: {:limited, wait}, else: PoliankaWeb.Account.verify(u, p)

    case res do
      {:limited, wait} ->
        limited(conn, wait)

      {:ok, user} ->
        PoliankaWeb.Account.succeeded(key)
        sign_in(conn, user, ip)

      :error ->
        PoliankaWeb.Account.failed(key)
        Process.sleep(1000)
        conn |> put_status(401) |> form("Wrong username or password.")
    end
  end

  def create(conn, _), do: form(conn, "Enter a username and a password.")

  defp create_first(conn, params) do
    ip = PoliankaWeb.ClientIp.get(conn)
    u = String.trim(to_string(params["username"] || ""))
    key = {ip, :setup}
    wait = Account.retry_after(key)

    if wait > 0 do
      limited(conn, wait)
    else
      case Account.create_first_user(u, params["password"], params["confirm"], params["token"]) do
        :ok ->
          Account.succeeded(key)
          sign_in(conn, u, ip)

        {:error, msg} ->
          Account.failed(key)
          status = if msg == "Wrong setup token.", do: 401, else: 400
          conn |> put_status(status) |> form(msg)
      end
    end
  end

  defp limited(conn, wait) do
    secs = div(wait + 999, 1000)

    conn
    |> put_resp_header("retry-after", Integer.to_string(secs))
    |> put_status(429)
    |> form("Too many failed sign-ins for this user from this address. Try again in #{secs} s.")
  end

  defp sign_in(conn, user, ip) do
    # live_socket_id lets logout disconnect this login's open LiveView sockets
    sock_id = "login:" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    Account.record_login(user, sock_id, ip, conn |> get_req_header("user-agent") |> List.first())

    conn
    |> configure_session(renew: true)
    |> put_session(:user, user)
    |> put_session(:live_socket_id, sock_id)
    |> redirect(to: "/")
  end

  def delete(conn, _) do
    if id = get_session(conn, :live_socket_id), do: PoliankaWeb.Account.revoke(get_session(conn, :user), id)
    conn |> configure_session(drop: true) |> redirect(to: "/login")
  end

  defp form(conn, err) do
    token = Plug.CSRFProtection.get_csrf_token()
    msg = if err, do: ~s(<p class="err">#{err}</p>), else: ""

    {title, body} =
      case Account.ensure_setup_token() do
        {:ok, path} -> {"create the first account", setup_form(token, path)}
        :exists -> {"sign in", sign_in_form(token)}
      end

    html(conn, """
    <!doctype html><html><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>polianka: #{title}</title>
    <style>
      body{font-family:system-ui,sans-serif;max-width:22rem;margin:4rem auto;padding:0 1rem;color:#222}
      input{display:block;width:100%;box-sizing:border-box;margin:.3rem 0 .9rem;padding:.5rem;font-size:1rem}
      button{padding:.5rem 1.2rem;font-size:1rem} .err{color:#b00} .note{color:#666;font-size:.9rem}
    </style></head><body>
    <h1>polianka</h1>
    #{msg}
    #{body}
    </body></html>
    """)
  end

  defp sign_in_form(token) do
    """
    <form method="post" action="/login">
      <input type="hidden" name="_csrf_token" value="#{token}">
      <label>Username<input name="username" autocomplete="username" autofocus></label>
      <label>Password<input name="password" type="password" autocomplete="current-password"></label>
      <button type="submit">Sign in</button>
    </form>
    """
  end

  defp setup_form(token, path) do
    """
    <h2>Create the first account</h2>
    <p class="note">This hub has no account yet. The setup token is in <code>#{Plug.HTML.html_escape(path)}</code> on the
    machine that runs the hub.</p>
    <form method="post" action="/login">
      <input type="hidden" name="_csrf_token" value="#{token}">
      <input type="hidden" name="setup" value="1">
      <label>Username<input name="username" autocomplete="username" autofocus></label>
      <label>Password<input name="password" type="password" autocomplete="new-password"></label>
      <label>Password again<input name="confirm" type="password" autocomplete="new-password"></label>
      <label>Setup token<input name="token" autocomplete="off"></label>
      <button type="submit">Create account</button>
    </form>
    """
  end
end
