defmodule PoliankaWeb.MonitorsLiveTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Polianka.Records.{Monitors, Record, Store}
  alias Polianka.Records.Monitors.{Log, Server}
  import Polianka.Test.MonitorsFx, only: [raw!: 2]

  @endpoint PoliankaWeb.Endpoint

  setup_all do
    Application.put_env(
      :polianka,
      PoliankaWeb.Endpoint,
      Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
        secret_key_base: String.duplicate("k", 64),
        server: false
      )
    )

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    unless Process.whereis(PoliankaWeb.Endpoint), do: start_supervised!(PoliankaWeb.Endpoint)
    :ok
  end

  setup do
    Log.clear()
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    st = {:conn, db}
    # the default name: "run now" on the page asks the node's server
    name = Server
    opts = [name: name, stores: [st], log: false, first_ms: 3_600_000, switch_store: st, slow_dir: nil]
    pid = start_supervised!({Server, opts})
    conn = build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})
    %{store: st, db: db, server: name, pid: pid, conn: conn}
  end

  test "a clean store shows every row zero or no data", %{store: st, server: srv, conn: conn} do
    {:ok, _} = Store.want(st, "lili", "watch", "w1", %{topic: "t1", owner: "node:t1"})
    r = Server.run_now(srv)
    assert Monitors.nonzero(r) == []
    {:ok, view, html} = live_isolated(conn, PoliankaWeb.MonitorsLive)
    assert html =~ "All monitors zero."
    assert has_element?(view, "#prop-SeenNotAboveWanted .mon-status", "zero")
    assert has_element?(view, "#prop-CopyFromHome .mon-status", "no data")
    assert has_element?(view, "#stores", "1 records")
  end

  test "a nonzero monitor comes first and folds out its samples", %{db: db, server: srv, conn: conn} do
    bad = %Record{
      kind: "message",
      id: "m1",
      half: "request",
      topic: "t1",
      owner: "session:a",
      writer: "hub",
      state: "new"
    }

    raw!(db, %{bad | data: %{"model_got" => 2}, seq: 1, updated_ms: 1})
    Server.run_now(srv)
    {:ok, view, html} = live_isolated(conn, PoliankaWeb.MonitorsLive)
    assert html =~ "1 monitor nonzero."
    [first | _] = Regex.scan(~r/id="prop-(\w+)"/, html) |> Enum.map(&List.last/1)
    assert first == "AtMostOnceToModel"
    refute has_element?(view, "#samples-AtMostOnceToModel")
    view |> element("#prop-AtMostOnceToModel button") |> render_click()
    assert has_element?(view, "#samples-AtMostOnceToModel", "message:m1")
  end

  test "switches with shadow counts, history and live push", %{store: st, server: srv, conn: conn} do
    {:ok, _} = Store.want(st, "lili", "switch", "wake:t1", %{topic: "t1", owner: "hub", data: %{"mode" => "shadow"}})
    Polianka.Records.Shadow.reset("wake", "t1")
    Server.run_now(srv)
    {:ok, view, html} = live_isolated(conn, PoliankaWeb.MonitorsLive)
    assert html =~ "Switches"
    assert has_element?(view, "#switch-t1-wake", "shadow")
    assert has_element?(view, "#history", "with a nonzero monitor")

    Polianka.PubSubSafe.broadcast(Server.topic(), {:monitors, %{Server.result() | rows: [], extras: %{rollback: true}}})
    assert render(view) =~ "Rollback is on"
  end

  test "run now asks the server for a pass without blocking the page", %{conn: conn} do
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.MonitorsLive)
    assert view |> element("#run-now") |> render_click() =~ "Running"
    assert eventually(fn -> render(view) =~ "Ran at" end)
  end

  test "run now says so when the server does not answer", %{conn: conn, pid: pid} do
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.MonitorsLive)
    :sys.suspend(pid)
    on_exit(fn -> Process.alive?(pid) && :sys.resume(pid) end)
    # a stray reply that is not the run's is ignored
    send(view.pid, {make_ref(), :ignored})
    assert view |> element("#run-now") |> render_click() =~ "Running"
    # the page still renders while the server is stuck
    assert render(view) =~ "Running"
    :sys.resume(pid)
    assert eventually(fn -> render(view) =~ "Ran at" end)
  end

  defp eventually(f, n \\ 50) do
    cond do
      f.() ->
        true

      n == 0 ->
        false

      true ->
        Process.sleep(20)
        eventually(f, n - 1)
    end
  end
end
