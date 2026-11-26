defmodule PoliankaWeb.Actions.PagesC do
  @moduledoc """
  Admin ops (row 34; TS ops.py `admin_app` /admin/*) as page actions. Host add/revoke and pairing decisions go
  through `PoliankaWeb.HomeLive.Pages.action/2` (swappable `:test_web_actions`); the rest are store/auth calls.
  Not ported: global_hold (§4.2 drop list), setup_code / set_password (users are read from the TS hub.db,
  Polianka.Auth), rebuild (projections replay from the event log on topic start).
  `config :polianka, :test_pages_c_actions, Mod` swaps this module in tests.
  """
  alias PoliankaWeb.HomeLive.Pages

  def impl, do: (Polianka.Config.get(:test_pages_c_actions) || __MODULE__)

  def run(fun, args), do: apply(impl(), fun, args)

  def add_host(alias), do: Pages.action(:add_workstation, [alias])
  def revoke_host(alias), do: Pages.action(:revoke_workstation, [alias])
  def decide_pair(code, approve?), do: Pages.action(:decide_pair, [code, approve?])

  @doc "Backup now (EventStore.backup_now)."
  def backup do
    case Polianka.EventStore.backup_now() do
      {:ok, _} = ok -> ok
      {:error, _} = e -> e
      other -> {:ok, other}
    end
  catch
    _, e -> {:error, inspect(e)}
  end

  @doc "Sign out every web session of every user; returns the count."
  def revoke_sessions(users) do
    {:ok, users |> Enum.map(&PoliankaWeb.Account.revoke_all/1) |> Enum.sum()}
  end

  @doc "Re-read the users table (after `user set-password` in the TS hub)."
  def reload_users do
    Polianka.Auth.reload()
    {:ok, map_size(Polianka.Auth.users())}
  end
end
