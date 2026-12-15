defmodule PoliankaWeb.FirstLoginTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  alias PoliankaWeb.{Account, HubSettings}

  @endpoint PoliankaWeb.Endpoint

  setup_all do
    unless Process.whereis(PoliankaWeb.Endpoint) do
      Application.put_env(
        :polianka,
        PoliankaWeb.Endpoint,
        Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
          secret_key_base: String.duplicate("k", 64),
          server: false
        )
      )

      {:ok, pid} = PoliankaWeb.Endpoint.start_link()
      Process.unlink(pid)
      on_exit(fn -> if Process.alive?(pid), do: Supervisor.stop(pid) end)
    end

    :ok
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "pfirst-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    old = Polianka.Config.get(:data_dir)
    Polianka.Config.put_test(:data_dir, dir)
    # no hub.db users (an empty, cached table)
    :persistent_term.put({Polianka.Auth, :users}, %{})
    Account.reset_limits()

    on_exit(fn ->
      Polianka.Config.put_test(:data_dir, old)
      :persistent_term.erase({Polianka.Auth, :users})
      Account.reset_limits()
      File.rm_rf(dir)
    end)

    {:ok, dir: dir}
  end

  defp token(dir), do: File.read!(Path.join(dir, "setup_token"))

  defp setup_post(params), do: build_conn() |> post("/login", Map.put(params, "setup", "1"))

  test "a hub with no account shows the setup form and writes a 0600 token", %{dir: dir} do
    html = build_conn() |> get("/login") |> html_response(200)
    assert html =~ "Create the first account"
    assert html =~ ~s(name="token")
    %File.Stat{mode: mode} = File.stat!(Path.join(dir, "setup_token"))
    assert Bitwise.band(mode, 0o777) == 0o600
    # the token is reused, not replaced
    t = token(dir)
    build_conn() |> get("/login")
    assert token(dir) == t
  end

  test "a wrong setup token gets 401 and creates no account", %{dir: dir} do
    build_conn() |> get("/login")
    conn = setup_post(%{"username" => "ada", "password" => "longenough", "confirm" => "longenough", "token" => "nope"})
    assert conn.status == 401
    refute Account.any_user?()
    assert File.exists?(Path.join(dir, "setup_token"))
  end

  test "the right token creates the account, signs in, and the normal form works after", %{dir: dir} do
    build_conn() |> get("/login")
    t = token(dir)

    conn =
      setup_post(%{"username" => "ada", "password" => "longenough", "confirm" => "longenough", "token" => t})

    assert redirected_to(conn) == "/"
    assert Plug.Conn.get_session(conn, :user) == "ada"
    refute File.exists?(Path.join(dir, "setup_token"))
    assert Account.any_user?()

    html = build_conn() |> get("/login") |> html_response(200)
    assert html =~ "Sign in"
    refute html =~ "Create the first account"

    conn = build_conn() |> post("/login", %{"username" => "ada", "password" => "longenough"})
    assert redirected_to(conn) == "/"
  end

  test "setup checks the username and the passwords", %{dir: dir} do
    build_conn() |> get("/login")
    t = token(dir)
    base = %{"username" => "ada", "password" => "longenough", "confirm" => "longenough", "token" => t}
    assert setup_post(%{base | "username" => "Bad Name"}).status == 400
    assert setup_post(%{base | "password" => "short", "confirm" => "short"}).status == 400
    assert setup_post(%{base | "confirm" => "different1"}).status == 400
    refute Account.any_user?()
  end

  test "once an account exists the setup form is gone and a setup post is refused", %{dir: dir} do
    HubSettings.put("password:lili", Argon2.hash_pwd_salt("right horse"))
    html = build_conn() |> get("/login") |> html_response(200)
    refute html =~ "Create the first account"
    refute File.exists?(Path.join(dir, "setup_token"))

    File.write!(Path.join(dir, "setup_token"), "forged")

    conn =
      setup_post(%{"username" => "eve", "password" => "longenough", "confirm" => "longenough", "token" => "forged"})

    assert conn.status in [400, 401]
    assert HubSettings.get("password:eve") == nil
  end

  test "a hub.db user also counts as an account" do
    :persistent_term.put({Polianka.Auth, :users}, %{"lili" => "x"})
    assert Account.any_user?()
    refute build_conn() |> get("/login") |> html_response(200) =~ "Create the first account"
  end

  test "the sign-in form names no user and no other hub" do
    HubSettings.put("password:lili", Argon2.hash_pwd_salt("right horse"))
    html = build_conn() |> get("/login") |> html_response(200)
    refute html =~ ~s(value="lili")
    refute html =~ "live hub"
  end

  test "the view base url follows the endpoint port" do
    url = Polianka.Config.Schema.Misc.default_view_base_url()
    assert url =~ ~r{^http://127\.0\.0\.1:\d+$}
  end
end
