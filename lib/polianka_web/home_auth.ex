defmodule PoliankaWeb.HomeAuth do
  @moduledoc """
  Who may use a home's pages (lane L, spec c15). On the hub this plug does nothing. On a home every request
  needs, checked per request and not once per socket:

    1. a tailnet login (`PoliankaWeb.TailscaleWhois`) in `config :polianka, :page_allowed_logins`;
    2. that login not revoked: a `page_access` record (kind homed on the hub, the machine reads its own copy,
       so the last copy holds while the hub is down) with id = login and wanted data `"revoked" => true`;
    3. a signed session (`:user`) or a live view cookie (`PoliankaWeb.ViewOnly` already ran in `:browser`
       and put `:user` for a view cookie that has not expired; actions stay read-only through
       `ViewOnly.actions_mod/1`). Cookies are signed with the endpoint's `secret_key_base`, so a home
       accepts the hub's cookie only when both run with the same key (`POLIANKA_SECRET_KEY_BASE`).

  The plug stores the login in the session (`"home_login"`); `on_mount/4` (in the `:authed` live session)
  re-checks revocation on every LiveView event, so a revoked login loses an open socket at its next event.

  A refused request gets 403; a missing session is sent to the hub's login (`config :polianka, :page_hub_url`).
  Opts (tests): `home?:` fun, `store:`, `allowed:`, `login:` fun of the conn.
  """
  @behaviour Plug
  import Plug.Conn
  alias Polianka.Records.{Record, Store}
  alias PoliankaWeb.{HomeEndpoint, HomeRedirect, TailscaleWhois}
  alias PoliankaWeb.Read.Home

  @kind "page_access"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    if Keyword.get(opts, :home?, &HomeRedirect.home?/0).() or HomeEndpoint.machine?(conn),
      do: check(conn, opts),
      else: conn
  end

  defp check(conn, opts) do
    login = Keyword.get(opts, :login, &TailscaleWhois.login/1).(conn)
    allowed = Keyword.get_lazy(opts, :allowed, fn -> Polianka.Config.get(:page_allowed_logins) end)
    store = Keyword.get_lazy(opts, :store, fn -> access_store(conn) end)

    cond do
      not is_binary(login) or login not in allowed -> refuse(conn, "not an allowed tailnet login")
      revoked?(store, login) -> refuse(conn, "access revoked")
      is_nil(get_session(conn, :user)) -> to_login(conn)
      true -> put_session(conn, "home_login", login)
    end
  end

  @doc "LiveView hook: on a home, every event first re-checks that the socket's login is not revoked."
  def on_mount(:default, _params, session, socket) do
    login = session["home_login"]

    if (HomeRedirect.home?() or HomeEndpoint.machine?(socket)) and is_binary(login) do
      {:cont, Phoenix.LiveView.attach_hook(socket, :home_auth, :handle_event, &event(login, &1, &2, &3))}
    else
      {:cont, socket}
    end
  end

  @doc false
  def event(login, _event, _params, socket, store \\ nil) do
    if revoked?(store || access_store(socket), login),
      do: {:halt, Phoenix.LiveView.redirect(socket, external: Polianka.Config.get(:page_hub_url) || "/")},
      else: {:cont, socket}
  end

  # a machine's pages endpoint reads the machine agent's copy of `page_access` (lane L2), a topic node its own
  defp access_store(conn_or_socket),
    do: if(HomeEndpoint.machine?(conn_or_socket), do: Polianka.Machine.Agent.store(), else: Home.store())

  @doc "True when the machine's copy of `page_access` revokes `login` (false when the store cannot be read)."
  @spec revoked?(Store.store(), String.t()) :: boolean
  def revoked?(store, login) do
    case Store.get(store, @kind, login, "wanted") do
      %Record{data: %{"revoked" => true}} = w -> not Record.ending?(w)
      _ -> false
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:home_auth_revoked, kind, reason, false)
  end

  defp refuse(conn, why), do: conn |> send_resp(403, why) |> halt()

  defp to_login(conn) do
    case Polianka.Config.get(:page_hub_url) do
      hub when is_binary(hub) ->
        url = String.trim_trailing(hub, "/") <> "/login?" <> URI.encode_query(%{"next" => HomeRedirect.path(conn)})
        conn |> Phoenix.Controller.redirect(external: url) |> halt()

      _ ->
        refuse(conn, "log in on the hub first")
    end
  end
end
