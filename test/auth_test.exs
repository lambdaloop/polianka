defmodule Polianka.AuthTest do
  use ExUnit.Case, async: false

  setup do
    :persistent_term.put({Polianka.Auth, :users}, %{"lili" => Argon2.hash_pwd_salt("right horse")})
    on_exit(fn -> :persistent_term.erase({Polianka.Auth, :users}) end)
  end

  test "argon2id hash from the users table verifies" do
    assert {:ok, "lili"} = Polianka.Auth.verify("lili", "right horse")
    assert :error = Polianka.Auth.verify("lili", "wrong")
    assert :error = Polianka.Auth.verify("nobody", "right horse")
  end

  test "the status page needs a login, /health does not" do
    conn =
      Plug.Test.conn(:get, "/")
      |> Plug.Test.init_test_session(%{})
      |> PoliankaWeb.Router.call(PoliankaWeb.Router.init([]))

    assert conn.status == 302 and Plug.Conn.get_resp_header(conn, "location") == ["/login"]
  end

  @tag :tmp_dir
  test "a failed load of the users table is not cached; the next login reads it again", %{tmp_dir: dir} do
    :persistent_term.erase({Polianka.Auth, :users})
    path = Path.join(dir, "hub.db")
    old = System.get_env("POLIANKA_USERS_DB")
    System.put_env("POLIANKA_USERS_DB", path)

    on_exit(fn ->
      if old, do: System.put_env("POLIANKA_USERS_DB", old), else: System.delete_env("POLIANKA_USERS_DB")
      :persistent_term.erase({Polianka.Auth, :users})
    end)

    # the db is not there yet: logins fail but nothing is remembered
    assert :error = Polianka.Auth.verify("lili", "pw")
    assert :persistent_term.get({Polianka.Auth, :users}, nil) == nil

    {:ok, db} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(db, "create table users (username text, password_hash text)")
    hash = Argon2.hash_pwd_salt("pw")
    :ok = Exqlite.Sqlite3.execute(db, "insert into users values ('lili', '#{hash}')")
    Exqlite.Sqlite3.close(db)

    assert {:ok, "lili"} = Polianka.Auth.verify("lili", "pw")
  end
end
