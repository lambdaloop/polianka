defmodule Polianka.PagesTest do
  @moduledoc "Lane L (spec c15): view tables, page cursor, page reconciler, hub redirect decision."
  use ExUnit.Case, async: true

  alias Polianka.EventStore.Sql
  alias Polianka.Pages.{Checks, PageCursor, Views}
  alias Polianka.Records.{ReconcilerKit, Store, Switch}
  alias PoliankaWeb.HomeRedirect

  @tid "t_home"

  # an in-memory core.db: the event store schema (records included) plus the view migration
  defp store do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))
    Sql.migrate!(db)
    {:conn, db}
  end

  defp put({:conn, db}, nid, eid, ord, extra \\ %{}) do
    data = JSON.encode!(Map.merge(%{"node" => nid, "entry_id" => eid, "ord" => ord, "kind" => "user"}, extra))

    {:ok, _} =
      Sql.all(
        db,
        "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES ('transcript_entry', ?1, ?2, ?3, 0) " <>
          "ON CONFLICT (kind, id) DO UPDATE SET data = excluded.data, topic = excluded.topic",
        [nid <> "/" <> eid, nid, data]
      )
  end

  defp del({:conn, db}, nid, eid),
    do: {:ok, _} = Sql.all(db, "DELETE FROM entities WHERE kind = 'transcript_entry' AND id = ?1", [nid <> "/" <> eid])

  defp seq(st), do: elem(Views.seq(st), 1)

  describe "view tables" do
    test "insert, update and delete each bump the seq and mark the row" do
      st = store()
      assert Views.present?(st) and seq(st) == 0
      put(st, "n1", "e1", 1)
      put(st, "n1", "e2", 2)
      put(st, "n2", "e1", 1)
      assert seq(st) == 3

      assert {:ok, [%{entry_id: "e1", ord: ord1}, %{entry_id: "e2", entry: %{"ord" => 2}}], 2} =
               Views.since(st, "n1", 0)

      assert ord1 == 1
      put(st, "n1", "e1", 1, %{"body" => "edited"})
      assert {:ok, [%{entry_id: "e1", entry: %{"body" => "edited"}}], 4} = Views.since(st, "n1", 2)
      del(st, "n1", "e2")
      assert {:ok, [%{entry_id: "e2", entry: nil}], 5} = Views.since(st, "n1", 4)
      assert {:ok, [], 5} = Views.since(st, "n1", 5)
      assert {:ok, [%{"entry_id" => "e1"}]} = Views.page(st, "n1", nil, 10)
    end

    test "page orders by ord, newest first, below a cursor" do
      st = store()
      for i <- [3, 1, 5, 2, 4], do: put(st, "n1", "e#{i}", i)
      assert {:ok, rows} = Views.page(st, "n1", nil, 2)
      assert Enum.map(rows, & &1["ord"]) == [5, 4]
      assert {:ok, rows} = Views.page(st, "n1", 4, 10)
      assert Enum.map(rows, & &1["ord"]) == [3, 2, 1]
    end

    test "a lost view table is refilled from entities at the next migration" do
      {:conn, db} = st = store()
      put(st, "n1", "e1", 1)
      put(st, "n1", "e2", 2)
      Sql.exec!(db, "DROP TABLE view_transcript")
      refute Views.present?(st)
      Views.migrate!(db)
      assert {:ok, [%{entry_id: "e1"}, %{entry_id: "e2"}], n} = Views.since(st, "n1", 0)
      assert n == seq(st) and n >= 2
      Views.migrate!(db)
      assert {:ok, [_, _], _} = Views.since(st, "n1", 0)
    end
  end

  describe "page cursor" do
    test "off while the page switch is old, then pulls changes only once each" do
      st = store()
      assert PageCursor.start(st, @tid, "n1") == nil
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "shadow")
      c = PageCursor.start(st, @tid, "n1")
      assert %PageCursor{cursor: 0} = c
      assert {:same, c} = PageCursor.pull(c)
      put(st, "n1", "e1", 1)
      put(st, "n2", "e1", 1)
      assert {:changed, c, [%{entry_id: "e1"}]} = PageCursor.pull(c)
      assert {:same, c} = PageCursor.pull(c)
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "old")
      assert PageCursor.pull(c) == :off
    end

    test "no hole: a change written between pulls is read by the next pull, the cursor never goes back" do
      st = store()
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      c = PageCursor.start(st, @tid, "n1")

      {c, seen} =
        Enum.reduce(1..20, {c, []}, fn i, {c, seen} ->
          put(st, "n1", "e#{i}", i)

          case PageCursor.pull(c) do
            {:changed, c, ch} -> {c, seen ++ Enum.map(ch, & &1.entry_id)}
            {:same, c} -> {c, seen}
          end
        end)

      assert seen == for(i <- 1..20, do: "e#{i}")
      assert PageCursor.advance(c, [], 0).cursor == c.cursor
    end

    test "a failed read keeps the cursor" do
      {:conn, db} = st = store()
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      c = PageCursor.start(st, @tid, "n1")
      Sql.exec!(db, "DROP TABLE view_transcript")
      assert {:error, c2, _} = PageCursor.pull(c)
      assert c2.cursor == c.cursor
    end
  end

  describe "page reconciler" do
    setup do
      st = ReconcilerKit.start_store(:event_store)
      {:ok, st: st}
    end

    defp run_page(st, address, extra \\ []) do
      ReconcilerKit.start_runner(
        st,
        [
          reconciler: Polianka.Pages.Reconciler,
          state: %{store: st, address: address},
          owner: "node:" <> @tid,
          kinds: ["page"]
        ] ++ extra
      )
    end

    @tag :capture_log
    test "fault: every hint lost and the first address read crashes, the page is still answered", %{st: st} do
      n = :counters.new(1, [])

      address = fn ->
        :counters.add(n, 1, 1)
        if :counters.get(n, 1) == 1, do: raise("boom"), else: "http://home:4100"
      end

      run_page(st, address, hint_filter: ReconcilerKit.drop_hints(:all))
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      {:ok, w} = Store.want(st, "hub", "page", @tid, topic: @tid, owner: "node:" <> @tid, data: %{"serve" => "home"})

      assert %{state: "ok", data: %{"address" => "http://home:4100"}} =
               ReconcilerKit.await_seen(st, "page", @tid, w.version)

      assert HomeRedirect.target(st, @tid, "/t/x") == "http://home:4100/t/x"
    end

    test "a wanted page is answered with the home's address and view seq", %{st: st} do
      run_page(st, "http://home:4100")
      {:ok, w} = Store.want(st, "hub", "page", @tid, topic: @tid, owner: "node:" <> @tid, data: %{"serve" => "home"})
      seen = ReconcilerKit.await_seen(st, "page", @tid, w.version)
      assert %{state: "ok", data: %{"address" => "http://home:4100", "views_seq" => n}} = seen
      assert is_integer(n)
      assert Store.caught_up?(Store.pair(st, "page", @tid))
      assert HomeRedirect.target(st, @tid, "/t/" <> @tid) == nil
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      assert HomeRedirect.target(st, @tid, "/t/x?a=1") == "http://home:4100/t/x?a=1"
    end

    test "a home with no address answers error and the hub keeps the page", %{st: st} do
      run_page(st, fn -> nil end)
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      {:ok, w} = Store.want(st, "hub", "page", @tid, topic: @tid, owner: "node:" <> @tid, data: %{"serve" => "home"})

      assert %{state: "error", reason: "home has no page address"} =
               ReconcilerKit.await_seen(st, "page", @tid, w.version)

      assert HomeRedirect.target(st, @tid, "/t/x") == nil
    end
  end

  describe "hub redirect" do
    defp seen_page(st, version_bump?, address) do
      {:ok, w} = Store.want(st, "hub", "page", @tid, topic: @tid, owner: "node:" <> @tid, data: %{"serve" => "home"})

      {:ok, _} =
        Store.see(st, "node:" <> @tid, "page", @tid,
          state: "ok",
          seen_version: w.version,
          reason: "serving",
          data: %{"address" => address}
        )

      if version_bump?, do: {:ok, _} = Store.want(st, "hub", "page", @tid, data: %{"serve" => "home", "n" => 2})
    end

    test "only a new switch with a caught-up ok seen half redirects" do
      st = store()
      seen_page(st, false, "http://home:4100/")
      assert HomeRedirect.target(st, @tid, "/t/a") == nil
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "shadow")
      assert HomeRedirect.target(st, @tid, "/t/a") == nil
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      assert HomeRedirect.target(st, @tid, "/t/a") == "http://home:4100/t/a"
      assert HomeRedirect.target(st, "t_other", "/t/a") == nil
    end

    test "a home not caught up keeps the page on the hub" do
      st = store()
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      seen_page(st, true, "http://home:4100")
      assert HomeRedirect.target(st, @tid, "/t/a") == nil
    end

    test "the plug redirects a topic GET, and never on a home or for other methods" do
      st = store()
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      seen_page(st, false, "http://home:4100")
      conn = fn m -> %{Plug.Test.conn(m, "/t/#{@tid}?x=1") | path_params: %{"tid" => @tid}} end

      hub = HomeRedirect.call(conn.("GET"), store: st, home?: fn -> false end)
      assert hub.halted and Plug.Conn.get_resp_header(hub, "location") == ["http://home:4100/t/#{@tid}?x=1"]
      refute HomeRedirect.call(conn.("GET"), store: st, home?: fn -> true end).halted
      refute HomeRedirect.call(conn.("POST"), store: st, home?: fn -> false end).halted
      refute HomeRedirect.call(conn.("GET"), store: store(), home?: fn -> false end).halted
    end

    test "flip old -> shadow -> new -> old, and the rollback flag, hand the page back to the hub path" do
      st = store()
      put(st, "s_a", "e1", 1)
      seen_page(st, false, "http://home:4100")
      assert HomeRedirect.target(st, @tid, "/t/x") == nil
      assert PageCursor.start(st, @tid, "s_a") == nil

      {:ok, _} = Switch.set(st, "lili", "page", @tid, "shadow")
      assert HomeRedirect.target(st, @tid, "/t/x") == nil
      assert %PageCursor{} = PageCursor.start(st, @tid, "s_a")

      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      assert HomeRedirect.target(st, @tid, "/t/x") == "http://home:4100/t/x"
      c = PageCursor.start(st, @tid, "s_a")

      # global rollback: the stored switch stays new, the mode in force is old
      Polianka.Config.put_test(:records_rollback, true)
      assert Switch.stored_mode(st, "page", @tid) == "new"
      assert HomeRedirect.target(st, @tid, "/t/x") == nil
      assert PageCursor.pull(c) == :off
      Polianka.Config.delete_test(:records_rollback)
      assert HomeRedirect.target(st, @tid, "/t/x") == "http://home:4100/t/x"

      # per-topic rollback: flip back to old; the open page record stays, the hub serves
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "old")
      assert HomeRedirect.target(st, @tid, "/t/x") == nil
      assert PageCursor.pull(c) == :off
      assert %{seen: %{state: "ok"}} = Store.pair(st, "page", @tid)
    end

    test "the serving set is read once per ttl, so an old-mode hub GET costs one term lookup" do
      st = store()
      assert HomeRedirect.serving(st, 0) == %{}
      seen_page(st, false, "http://home:4100")
      assert HomeRedirect.serving(st, 4_999) == %{}
      assert HomeRedirect.serving(st, 5_000) == %{@tid => true}
    end
  end

  describe "monitor checks" do
    test "zero on a normal store, nonzero when a view row is lost or ahead, page_stuck counts lagging homes" do
      {:conn, db} = st = store()
      for i <- 1..5, do: put(st, "n1", "e#{i}", i)
      put(st, "n1", "e2", 2, %{"text" => "edited"})
      del(st, "n1", "e3")
      assert Checks.run(st) == %{view_holes: 0, view_ahead: 0, page_stuck: 0}

      Sql.exec!(db, "DELETE FROM view_transcript WHERE entry_id = 'e4'")
      assert Checks.view_holes(st) == 1
      Sql.exec!(db, "UPDATE view_transcript SET seq = 999 WHERE entry_id = 'e5'")
      assert Checks.view_ahead(st) == 1

      seen_page(st, true, "http://home:4100")
      assert Checks.page_stuck(st) == 1
      assert Checks.page_stuck(st, now_ms: System.system_time(:millisecond), grace_ms: 60_000) == 0
    end
  end

  describe "issue regressions" do
    # issue #1: hub pages went stale when a pubsub message was lost, the cache was dropped, or the hub restarted.
    # The page pulls by cursor, so a lost hint costs at most one pull period and a fresh cursor reads everything.
    test "#1 lost hints and a lost cursor still end with every entry shown" do
      st = store()
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      c = PageCursor.start(st, @tid, "n1")
      for i <- 1..3, do: put(st, "n1", "e#{i}", i)
      # no hint was ever delivered: the timer pull alone finds all three
      assert {:changed, c, ch} = PageCursor.pull(c)
      assert Enum.map(ch, & &1.entry_id) == ["e1", "e2", "e3"]
      put(st, "n1", "e4", 4)
      # cache loss / hub restart: the cursor is gone, a new one starts from the full page
      _ = c
      fresh = PageCursor.start(st, @tid, "n1")
      assert {:ok, rows} = Views.page(st, "n1", nil, 50)
      assert Enum.map(rows, & &1["entry_id"]) == ["e4", "e3", "e2", "e1"]
      assert {:same, _} = PageCursor.pull(fresh)
      assert Checks.view_holes(st) == 0
    end

    # issue #9: bubbles out of order or doubled. An edited entry is one view row that moves to the new seq.
    test "#9 an edited or replayed entry is one row, in ord order" do
      st = store()
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")
      c = PageCursor.start(st, @tid, "n1")
      put(st, "n1", "e2", 2)
      put(st, "n1", "e1", 1)
      put(st, "n1", "e2", 2, %{"text" => "again"})
      put(st, "n1", "e2", 2, %{"text" => "again"})
      assert {:changed, _c, ch} = PageCursor.pull(c)
      assert Enum.map(ch, & &1.entry_id) == ["e1", "e2"]
      assert {:ok, rows} = Views.page(st, "n1", nil, 50)
      assert Enum.map(rows, & &1["entry_id"]) == ["e2", "e1"]
      assert hd(rows)["text"] == "again"
    end
  end

  defp p95(us), do: us |> Enum.sort() |> Enum.at(div(length(us) * 95, 100) - 1)

  describe "speed budget" do
    @describetag :budget
    # spec c15: a page read under 50 ms, a new record on screen under 250 ms (pull period excluded: it is a tick)
    test "50k entries over 20 sessions: page read and new record p95 within budget" do
      {:conn, db} = st = store()
      {:ok, _} = Sql.all(db, "BEGIN", [])
      for i <- 1..50_000, do: put(st, "n#{rem(i, 20)}", "e#{i}", i)
      {:ok, _} = Sql.all(db, "COMMIT", [])
      {:ok, _} = Switch.set(st, "lili", "page", @tid, "new")

      reads =
        for k <- 1..40 do
          before = if rem(k, 2) == 0, do: nil, else: 20_000 + k * 100
          {us, {:ok, rows}} = :timer.tc(fn -> Views.page(st, "n#{rem(k, 20)}", before, 200) end)
          assert length(rows) == 200
          us
        end

      assert p95(reads) < 50_000, "page read p95 #{p95(reads)} us"

      # first paint: the page read plus the cursor start
      paints =
        for k <- 1..20 do
          {us, _} =
            :timer.tc(fn ->
              {:ok, _} = Views.page(st, "n#{k - 1}", nil, 200)
              %PageCursor{} = PageCursor.start(st, @tid, "n#{k - 1}")
            end)

          us
        end

      assert p95(paints) < 50_000, "first paint p95 #{p95(paints)} us"

      c = PageCursor.start(st, @tid, "n1")

      {pulls, _} =
        Enum.map_reduce(1..20, c, fn k, c ->
          put(st, "n1", "new#{k}", 100_000 + k)
          {us, {:changed, c, [%{entry_id: id}]}} = :timer.tc(fn -> PageCursor.pull(c) end)
          assert id == "new#{k}"
          {us, c}
        end)

      assert p95(pulls) < 250_000, "new record p95 #{p95(pulls)} us"
    end
  end
end
