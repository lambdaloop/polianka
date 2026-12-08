defmodule PoliankaWeb.ViewOnly do
  @moduledoc """
  Read-only "view cookies" for sessions (tool `hub_view_cookie`): a signed `_polianka_elixir`
  session cookie with `user: "lili"` plus `view_only: true`, `viewer: <session id>` and
  `exp: <unix s>` (at most one hour out). Lets an agent look at the live hub from its sandbox
  (playwright scripts read `PE_COOKIE`) without any write power.

  Enforcement, all central:
    * this module as a plug (router `:browser` / `:api_session` pipelines and `RequireLogin`):
      an expired view cookie is dropped and treated as logged out; a live one may only
      GET/HEAD, and never reaches `/dashboard` (LiveDashboard can kill processes).
    * `PoliankaWeb.LiveAuth` (on_mount): refuses an expired view cookie, sets the process flag
      read by `actions_mod/1` (so LiveComponents get `PoliankaWeb.ViewOnly.Actions`, whose every
      write returns `{:error, "read-only view"}`), and attaches a `handle_event` hook that halts
      every event outside `@read_events` with the flash "read-only view".
  """
  import Plug.Conn
  require Logger

  @max_ttl 3600
  @flag :polianka_view_only
  @msg "read-only view"

  # LiveView events that only change what this page shows (filters, popups, paging, search)
  @read_events ~w(all-kinds allcards cap close drawer ev exp figsall filter full kind more
    open pop popclose popkey popnav prefetch refresh rows search side_done view menu jobs_open jobs_close)

  def msg, do: @msg
  def max_ttl, do: @max_ttl
  def read_events, do: @read_events

  @doc "Base URL a session uses to reach the live hub."
  def base_url, do: Polianka.Config.get(:view_base_url)

  @doc "Cookie name of the hub session store."
  def cookie_name, do: "_polianka_elixir"

  @doc """
  Mint a view-only session cookie for `viewer`, valid until `exp` (unix seconds, clamped to
  `now + #{@max_ttl}`). Returns `%{cookie, name, exp, expires_at, base_url}`.
  """
  def mint(viewer, exp, now \\ System.os_time(:second), endpoint \\ PoliankaWeb.Endpoint)
      when is_binary(viewer) do
    exp = min(exp, now + @max_ttl)

    opts =
      Plug.Session.init(
        store: :cookie,
        key: cookie_name(),
        signing_salt: "pe-sess",
        same_site: "Lax",
        max_age: @max_ttl
      )

    conn =
      Plug.Test.conn(:get, "/")
      |> Map.put(:secret_key_base, secret_key_base(endpoint))
      |> Plug.Session.call(opts)
      |> fetch_session()
      |> put_session(:user, "lili")
      |> put_session(:view_only, true)
      |> put_session(:viewer, viewer)
      |> put_session(:exp, exp)
      |> send_resp(200, "")

    %{
      "cookie" => conn.resp_cookies[cookie_name()].value,
      "name" => cookie_name(),
      "exp" => exp,
      "expires_at" => exp |> DateTime.from_unix!() |> DateTime.to_iso8601(),
      "base_url" => base_url()
    }
  end

  @doc """
  The topic link's `view_cookie` question. A topic node has no endpoint secret, so core mints for the `viewer`
  named in `args`, `minutes` from core's own clock (`mint/4` clamps to `now + #{@max_ttl}`). Returns
  `{:ok, map}` as `mint/4` does, or `{:error, text}`. The map holds the cookie: callers must never log it.
  """
  def mint_for_topic(%{"viewer" => viewer, "minutes" => mins})
      when is_binary(viewer) and viewer != "" and is_integer(mins) and mins > 0 do
    now = System.os_time(:second)
    {:ok, mint(viewer, now + mins * 60, now)}
  rescue
    e -> {:error, Exception.message(e)}
  end

  def mint_for_topic(_), do: {:error, "view_cookie needs a viewer and minutes"}

  @doc """
  The secret that signs the cookie. Phoenix keeps it in the endpoint's config table, which exists only while
  the endpoint runs; without it (no web endpoint in this role, or a restart in progress) the same value from
  the application env (config/runtime.exs) is used, counted as `ets_missing:endpoint_config`.
  """
  def secret_key_base(endpoint \\ PoliankaWeb.Endpoint) do
    if :ets.whereis(endpoint) == :undefined do
      Polianka.Counters.fallback("ets_missing:endpoint_config", endpoint)

      case Polianka.Config.module_opts(endpoint)[:secret_key_base] do
        secret when is_binary(secret) -> secret
        _ -> raise "no secret_key_base for #{inspect(endpoint)}: its config table is missing and the app env has none"
      end
    else
      endpoint.config(:secret_key_base)
    end
  end

  @doc "True when a session map (string keys) is a view cookie."
  def view?(session) when is_map(session), do: session["view_only"] == true
  def view?(_), do: false

  @doc "True when a view cookie's `exp` is missing, malformed or past."
  def expired?(session, now \\ System.os_time(:second)) do
    case session["exp"] do
      e when is_integer(e) -> e <= now or e > now + @max_ttl * 24
      _ -> true
    end
  end

  # ------------------------------------------------------------------ plug

  def init(o), do: o

  def call(conn, _) do
    session = get_session(conn)

    cond do
      not view?(session) -> conn
      expired?(session) -> conn |> configure_session(drop: true) |> clear_session() |> assign(:view_expired, true)
      conn.method not in ["GET", "HEAD"] -> refuse(conn)
      String.starts_with?(conn.request_path, "/dashboard") -> refuse(conn)
      true -> assign(conn, :view_only, true)
    end
  end

  defp refuse(conn) do
    Logger.info("view-only refused #{conn.method} #{conn.request_path} viewer=#{get_session(conn, :viewer)}")

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(403, ~s({"error":"#{@msg}"}))
    |> halt()
  end

  # ------------------------------------------------------------------ LiveView

  @doc "Mark this (LiveView) process view-only."
  def activate, do: Process.put(@flag, true)
  def active?, do: Process.get(@flag) == true

  @doc "The actions module for this process: the refusing stub when view-only."
  def actions_mod(mod), do: if(active?(), do: PoliankaWeb.ViewOnly.Actions, else: mod)

  @doc "on_mount part (called by LiveAuth for a view cookie): {:cont, socket} | {:halt, socket}."
  def mount(session, socket) do
    if expired?(session) do
      {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
    else
      activate()

      socket =
        socket
        |> Phoenix.Component.assign(:view_only, true)
        |> Phoenix.LiveView.attach_hook(:view_only, :handle_event, fn ev, _p, s -> event(ev, s, session) end)

      {:cont, socket}
    end
  end

  defp event(ev, s, session) do
    cond do
      expired?(session) ->
        {:halt, Phoenix.LiveView.redirect(s, to: "/login")}

      ev in @read_events ->
        {:cont, s}

      true ->
        Logger.info("view-only refused event=#{ev} view=#{inspect(s.view)} viewer=#{session["viewer"]}")
        {:halt, s |> Phoenix.LiveView.put_flash(:error, @msg) |> Phoenix.Component.assign(:flash_msg, @msg)}
    end
  end
end

defmodule PoliankaWeb.ViewOnly.Actions do
  @moduledoc """
  Stand-in for `PoliankaWeb.Actions` (and `.Extra`) in a view-only LiveView: every function
  of theirs exists here with the same arity and returns `{:error, "read-only view"}`, except
  pure reads/formatters (`list_*`, `*_text`, `replay_actor`) which pass through.
  """
  require PoliankaWeb.Actions
  require PoliankaWeb.Actions.Extra
  require PoliankaWeb.Actions.PagesA

  @passthrough ~r/^(list_|get_|replay_actor$)|_text$/

  funs =
    for mod <- [PoliankaWeb.Actions, PoliankaWeb.Actions.Extra, PoliankaWeb.Actions.PagesA],
        {f, a} <- mod.__info__(:functions),
        not String.starts_with?(Atom.to_string(f), "__"),
        do: {mod, f, a}

  for {mod, f, a} <- Enum.uniq_by(funs, fn {_, f, a} -> {f, a} end) do
    args = Macro.generate_arguments(a, __MODULE__)

    if Regex.match?(@passthrough, Atom.to_string(f)) do
      def unquote(f)(unquote_splicing(args)), do: unquote(mod).unquote(f)(unquote_splicing(args))
    else
      def unquote(f)(unquote_splicing(args)) do
        _ = {unquote_splicing(args)}
        {:error, PoliankaWeb.ViewOnly.msg()}
      end
    end
  end
end
