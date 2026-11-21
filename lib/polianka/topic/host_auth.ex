defmodule Polianka.Topic.HostAuth do
  @moduledoc """
  Ext host tokens (hub auth `check_host_token`): a token is valid when sha256(token) matches a
  non-revoked row of the `hosts` table, and its alias equals the hello's `host` when given.

  Sources, merged: the hub.db copy (POLIANKA_HOSTS_DB, else POLIANKA_USERS_DB, else var/import/hub.db,
  read-only, cached), `config :polianka, :ext_hosts, %{"token" => "alias"}`, and
  POLIANKA_EXT_TOKENS="alias:token,alias2:token2" (dev/e2e).
  """
  @key {__MODULE__, :hosts}

  def check(token, alias \\ nil)
  def check(token, alias) when is_binary(token) and token != "" do
    h = :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)

    case Map.fetch(hosts(), h) do
      {:ok, a} when alias == nil or a == alias -> {:ok, a}
      _ -> :error
    end
  end

  def check(_, _), do: :error

  def hosts do
    case :persistent_term.get(@key, nil) do
      nil ->
        h = load()
        :persistent_term.put(@key, h)
        h

      h ->
        h
    end
  end

  def reload, do: :persistent_term.erase(@key) && hosts()

  defp sha(t), do: :crypto.hash(:sha256, t) |> Base.encode16(case: :lower)

  defp load do
    cfg = Application.get_env(:polianka, :ext_hosts, %{}) |> Map.new(fn {t, a} -> {sha(t), a} end)

    envt =
      System.get_env("POLIANKA_EXT_TOKENS", "")
      |> String.split(",", trim: true)
      |> Enum.flat_map(fn s ->
        case String.split(s, ":", parts: 2) do
          [a, t] when t != "" -> [{sha(t), a}]
          _ -> []
        end
      end)
      |> Map.new()

    Map.merge(Map.merge(from_db(), cfg), envt)
  end

  defp from_db do
    path = System.get_env("POLIANKA_HOSTS_DB") || System.get_env("POLIANKA_USERS_DB", Path.expand("var/import/hub.db"))

    with true <- File.exists?(path),
         {:ok, db} <- Exqlite.Sqlite3.open(path, mode: :readonly),
         {:ok, st} <- Exqlite.Sqlite3.prepare(db, "select token_sha256, alias from hosts where revoked_at is null"),
         {:ok, rows} <- Exqlite.Sqlite3.fetch_all(db, st) do
      Exqlite.Sqlite3.release(db, st)
      Exqlite.Sqlite3.close(db)
      Map.new(rows, fn [h, a] -> {String.downcase(h), a} end)
    else
      _ -> %{}
    end
  end
end
