defmodule PoliankaWeb.SearchLiveTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Polianka.{EventStore, Search}

  @endpoint PoliankaWeb.Endpoint

  setup_all do
    # same as PoliankaWeb.PagesTestEndpoint.ensure/0 (defined in pages_test.exs, absent when run alone)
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

  defp stop(p) do
    Process.unlink(p)
    GenServer.stop(p)
  catch
    :exit, _ -> :ok
  end

  setup do
    dir = PoliankaWeb.Fixtures.tmp_dir!("pe-search-live")

    {:ok, store} =
      EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil)

    Process.unlink(store)

    {:ok, _} =
      EventStore.append(store, "t1", [
        %{
          "type" => "post.created",
          "class" => "fact",
          "node" => "n1",
          "ts" => "2026-11-20T10:00:00Z",
          "payload" => %{"id" => "p1", "text" => "gradient <b>checkpoint</b> saved", "takeaway" => "Checkpoint saved"}
        },
        %{
          "type" => "ledger.appended",
          "class" => "fact",
          "node" => nil,
          "ts" => "2026-11-20T10:00:00Z",
          "payload" => %{"entry" => %{"id" => "e1", "text" => "always checkpoint hourly"}}
        }
      ])

    {:ok, s} = Search.start_link(path: Path.join(dir, "search.db"), store: store, transcript_ms: nil, subscribe: false)
    Process.unlink(s)
    true = Search.await_backfill(s, 10_000)

    on_exit(fn ->
      for p <- [s, store], do: stop(p)
      File.rm_rf(dir)
    end)

    {:ok, conn: build_conn()}
  end

  test "empty state, then a query shows hits linking to node and topic", %{conn: conn} do
    {:ok, view, html} = live_isolated(conn, PoliankaWeb.SearchLive)
    assert html =~ "Search everything"

    html = view |> form("#search-form", %{q: "checkpoint"}) |> render_submit()
    assert html =~ "2 results"
    assert has_element?(view, ~s(#search-hits a[href="/n/n1"]))
    assert has_element?(view, ~s(#search-hits a[href="/t/t1/ledger"]))
    assert has_element?(view, "#search-hits mark", "checkpoint")
    # snippet text is escaped, never raw HTML
    refute html =~ "<b>checkpoint"
  end

  test "kind filter narrows the hits", %{conn: conn} do
    {:ok, view, _} = live_isolated(conn, PoliankaWeb.SearchLive, session: %{"q" => "checkpoint"})
    html = view |> element("#kind-ledger") |> render_click()
    assert html =~ "1 result"
    refute has_element?(view, ~s(#search-hits a[href="/n/n1"]))
  end

  test "no matches", %{conn: conn} do
    {:ok, _view, html} = live_isolated(conn, PoliankaWeb.SearchLive, session: %{"q" => "nonexistentword"})
    assert html =~ "No matches"
  end

  test "GET /api/search returns JSON hits" do
    conn =
      PoliankaWeb.SearchController.index(build_conn(:get, "/api/search"), %{"q" => "checkpoint", "kinds" => "post"})

    body = JSON.decode!(conn.resp_body)
    assert [%{"doc_id" => "post:p1", "link" => "/n/n1", "snippet" => snip}] = body["hits"]
    assert snip =~ "⟦checkpoint⟧"
    assert body["total"] == 1
  end
end
