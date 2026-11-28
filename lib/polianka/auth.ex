defmodule Polianka.Auth do
  @moduledoc """
  Password login, same credentials as the TS hub (argon2id hashes from its `users` table).
  Side by side: hashes are read once from the hub.db copy (POLIANKA_USERS_DB, default
  var/import/hub.db) or from Polianka's own store once phase 1 imports users. No passkeys (L-7JGF-0062).
  """
  @key {__MODULE__, :users}

  def users do
    case :persistent_term.get(@key, nil) do
      nil ->
        # only a successful read is kept: a failed one (db missing or locked) is retried by the next login
        case load() do
          {:ok, u} ->
            :persistent_term.put(@key, u)
            u

          :error ->
            %{}
        end

      u ->
        u
    end
  end

  def reload, do: :persistent_term.erase(@key) && users()

  @doc "Returns {:ok, username} or :error; an unknown user still costs one argon2 verify."
  def verify(username, password) when is_binary(username) and is_binary(password) do
    case Map.fetch(users(), username) do
      {:ok, hash} ->
        if Argon2.verify_pass(password, hash), do: {:ok, username}, else: :error

      :error ->
        Argon2.no_user_verify()
        :error
    end
  end

  def verify(_, _), do: :error

  defp load do
    path = System.get_env("POLIANKA_USERS_DB", Path.expand("var/import/hub.db"))

    with true <- File.exists?(path),
         {:ok, db} <- Exqlite.Sqlite3.open(path, mode: :readonly),
         {:ok, st} <-
           Exqlite.Sqlite3.prepare(db, "select username, password_hash from users where password_hash is not null"),
         {:ok, rows} <- Exqlite.Sqlite3.fetch_all(db, st) do
      Exqlite.Sqlite3.release(db, st)
      Exqlite.Sqlite3.close(db)
      {:ok, Map.new(rows, fn [u, h] -> {u, h} end)}
    else
      _ -> :error
    end
  end
end
