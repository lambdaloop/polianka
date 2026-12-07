defmodule PoliankaWeb.HomeAuthTest do
  @moduledoc "Lane L (spec c15): who may use a home's pages, and which pages a home serves."
  use ExUnit.Case, async: true
  import Plug.Test

  alias Polianka.EventStore.Sql
  alias Polianka.Records.Store
  alias PoliankaWeb.{HomeAuth, HomeRole, TailscaleWhois}

  defp store do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))
    Sql.migrate!(db)
    {:conn, db}
  end

  defp req(path, params, user \\ "lili") do
    conn(:get, path)
    |> Map.put(:path_params, params)
    |> init_test_session(if(user, do: %{user: user}, else: %{}))
  end

  defp auth(conn, st, login, home? \\ true),
    do: HomeAuth.call(conn, home?: fn -> home? end, store: st, allowed: ["lili@x"], login: fn _ -> login end)

  describe "home auth" do
    test "an allowed login with a session passes, every other request is refused" do
      st = store()
      c = req("/t/t1", %{"tid" => "t1"})
      refute auth(c, st, "lili@x").halted
      assert %{status: 403, halted: true} = auth(c, st, "eve@x")
      assert %{status: 403} = auth(c, st, nil)
      assert %{status: 403} = auth(req("/t/t1", %{"tid" => "t1"}, nil), st, "lili@x")
    end

    test "a live view cookie passes (read-only), an expired one is sent to log in" do
      st = store()
      now = System.os_time(:second)
      live = %{user: "lili", view_only: true, viewer: "s1", exp: now + 600}
      expired = %{live | exp: now - 1}

      view = fn sess ->
        conn(:get, "/t/t1")
        |> Map.put(:path_params, %{"tid" => "t1"})
        |> init_test_session(sess)
        |> PoliankaWeb.ViewOnly.call([])
      end

      c = view.(live)
      refute c.halted
      assert Plug.Conn.get_session(auth(c, st, "lili@x"), "home_login") == "lili@x"
      assert %{status: 403, resp_body: "log in on the hub first"} = auth(view.(expired), st, "lili@x")
    end

    test "an open socket loses access at its next event once the login is revoked" do
      st = store()
      socket = %Phoenix.LiveView.Socket{}
      assert {:cont, _} = HomeAuth.event("lili@x", "send", %{}, socket, st)
      {:ok, _} = Store.want(st, "hub", "page_access", "lili@x", owner: "machine:m1", data: %{"revoked" => true})
      assert {:halt, %{redirected: {:redirect, _}}} = HomeAuth.event("lili@x", "send", %{}, socket, st)
      assert {:cont, _} = HomeAuth.on_mount(:default, %{}, %{}, socket)
    end

    test "on the hub it does nothing" do
      refute auth(req("/t/t1", %{}, nil), store(), nil, false).halted
    end

    test "a revoked login is refused from the machine's own copy, and allowed again once unrevoked" do
      st = store()
      c = req("/t/t1", %{"tid" => "t1"})
      {:ok, _} = Store.want(st, "hub", "page_access", "lili@x", owner: "machine:m1", data: %{"revoked" => true})
      assert %{status: 403, resp_body: "access revoked"} = auth(c, st, "lili@x")
      {:ok, _} = Store.want(st, "hub", "page_access", "lili@x", owner: "machine:m1", data: %{"revoked" => false})
      refute auth(c, st, "lili@x").halted
    end

    test "an unreadable store does not lock the owner out" do
      refute HomeAuth.revoked?(:no_such_store, "lili@x")
    end

    test "the tailnet login header is believed only from the loopback proxy" do
      c = conn(:get, "/") |> Plug.Conn.put_req_header("tailscale-user-login", "lili@x")
      assert TailscaleWhois.header_login(%{c | remote_ip: {127, 0, 0, 1}}) == "lili@x"
      assert TailscaleWhois.header_login(%{c | remote_ip: {100, 64, 0, 7}}) == nil
      assert TailscaleWhois.header_login(conn(:get, "/")) == nil
    end
  end

  describe "home role" do
    defp role(conn, home? \\ true), do: HomeRole.call(conn, home?: fn -> home? end, topic: "t1")

    test "the homed topic and topic-less routes are served, other topics are refused" do
      refute role(req("/t/t1", %{"tid" => "t1"})).halted
      refute role(req("/machine", %{})).halted
      assert %{status: 404, halted: true} = role(req("/t/t2", %{"tid" => "t2"}))
      refute role(req("/t/t2", %{"tid" => "t2"}), false).halted
    end
  end
end
