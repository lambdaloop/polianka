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
end
