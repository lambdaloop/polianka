defmodule PoliankaWeb.SessionPlug do
  @moduledoc """
  Plug.Session with per-request cookie flags (TS hub auth/web.py is_secure): the cookie gets `Secure`
  when the request came over https (directly, or via X-Forwarded-Proto from a trusted loopback proxy
  such as `tailscale serve`). `max_age` (seconds) comes from `config :polianka, :session_max_age`
  (env POLIANKA_SESSION_MAX_AGE in releases), default 30 days.
  """
  @behaviour Plug

  @default_max_age 30 * 24 * 3600

  def max_age do
    case Application.get_env(:polianka, :session_max_age) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_max_age
    end
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, base) do
    secure = PoliankaWeb.ClientIp.https?(conn)
    opts = Keyword.merge(base, secure: secure, max_age: max_age())
    key = {__MODULE__, opts}

    init =
      case :persistent_term.get(key, nil) do
        nil -> tap(Plug.Session.init(opts), &:persistent_term.put(key, &1))
        i -> i
      end

    Plug.Session.call(conn, init)
  end
end
