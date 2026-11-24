defmodule PoliankaWeb.TopicRedirect do
  @moduledoc """
  GET /t/:tid opens the topic manager's session page (/n/<manager>). Doing it here, before the
  LiveView, saves a dead render plus a socket join; TopicLive.mount keeps the same navigate for
  live navigation, and topics without a manager fall through to the overview.
  """
  @behaviour Plug
  alias PoliankaWeb.HomeLive.Pages

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "GET", path_params: %{"tid" => tid}} = conn, _opts) when is_binary(tid) do
    mod = Pages.read_mod()
    fun = if Code.ensure_loaded?(mod) and function_exported?(mod, :manager, 2), do: :manager, else: :topic

    case Pages.read(fun, [tid]) do
      {:ok, %{manager: mgr}} when is_binary(mgr) ->
        conn |> Phoenix.Controller.redirect(to: "/n/#{mgr}") |> Plug.Conn.halt()

      _ ->
        conn
    end
  end

  def call(conn, _opts), do: conn
end
