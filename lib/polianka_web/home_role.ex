defmodule PoliankaWeb.HomeRole do
  @moduledoc """
  What a home serves (lane L, spec c15). On the hub this plug does nothing. On a home a topic or session page
  (`/t/:tid...`, `/n/:nid...`) is served only for the topic this node homes; any other topic page is sent back
  to the hub (`config :polianka, :page_hub_url`), or answered 404 when no hub url is known. Routes that name
  no topic pass. Opts (tests): `home?:` fun, `topic:` (the homed topic).
  """
  @behaviour Plug
  import Plug.Conn
  alias PoliankaWeb.HomeRedirect

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    if Keyword.get(opts, :home?, &HomeRedirect.home?/0).(), do: check(conn, opts), else: conn
  end

  defp check(conn, opts) do
    mine = Keyword.get_lazy(opts, :topic, &PoliankaWeb.Read.Home.topic/0)

    case HomeRedirect.topic(conn.path_params) do
      nil -> conn
      ^mine -> conn
      _other -> to_hub(conn)
    end
  end

  defp to_hub(conn) do
    case Application.get_env(:polianka, :page_hub_url) do
      hub when is_binary(hub) ->
        conn
        |> Phoenix.Controller.redirect(external: String.trim_trailing(hub, "/") <> HomeRedirect.path(conn))
        |> halt()

      _ ->
        conn |> send_resp(404, "this machine does not home that topic") |> halt()
    end
  end
end
