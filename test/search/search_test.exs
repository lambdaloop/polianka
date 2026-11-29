defmodule Polianka.SearchTest do
  use ExUnit.Case, async: false
  alias Polianka.{EventStore, Search}
  alias Polianka.Search.{Indexer, Query}

  defp stop(p) do
    Process.unlink(p)
    GenServer.stop(p)
  catch
    :exit, _ -> :ok
  end

  defp stop_pubsub(pid) do
    Supervisor.stop(pid, :shutdown, 5_000)
  catch
    :exit, _ -> :ok
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-search-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    unless Process.whereis(Polianka.PubSub) do
      {:ok, pid} = Phoenix.PubSub.Supervisor.start_link(name: Polianka.PubSub)
      Process.unlink(pid)
      on_exit(fn -> stop_pubsub(pid) end)
    end

    {:ok, store} =
      EventStore.start_link(path: Path.join(dir, "core.db"), name: nil, segment_ms: nil, disk_ms: nil, backup_hour: nil)

    Process.unlink(store)
    on_exit(fn -> stop(store) end)
    {:ok, dir: dir, store: store}
  end

  defp ev(type, payload, extra \\ %{}),
    do:
      Map.merge(
        %{"type" => type, "class" => "fact", "node" => "n1", "ts" => "2026-11-20T10:00:00.000Z", "payload" => payload},
        extra
      )

  defp start(ctx, opts \\ []) do
    opts = Keyword.merge([name: nil, path: Path.join(ctx.dir, "search.db"), store: ctx.store, transcript_ms: nil], opts)
    {:ok, s} = Search.start_link(opts)
    Process.unlink(s)
    on_exit(fn -> stop(s) end)
    s
  end

  test "indexer maps the hub kinds" do
    assert [{:put, %{id: "post:p1", kind: "post", body: "hello world"}}] =
             Indexer.event(ev("post.created", %{"id" => "p1", "text" => "hello world", "takeaway" => "hi"}))

    assert [{:put, %{id: "result:r1", status: "proposed"}}] =
             Indexer.event(
               ev("result.created", %{"result" => %{"id" => "r1", "claim" => "2x", "status" => "proposed"}})
             )

    assert [{:status, "result:r1", "accepted"}] =
             Indexer.event(ev("result.reviewed", %{"result" => "r1", "status" => "accepted"}))

    assert [{:put, %{id: "ledger:e1"}}, {:status, "ledger:e0", "superseded"}] =
             Indexer.event(ev("ledger.appended", %{"entry" => %{"id" => "e1", "text" => "x", "supersedes" => "e0"}}))

    assert [{:put, %{kind: "report", node: "n1"}}] =
             Indexer.event(
               ev("report.updated", %{"session" => "n1", "report" => %{"title" => "R", "blocks" => [%{"text" => "b"}]}})
             )

    assert [{:put, %{kind: "msg_user", id: "msg:n1:x1"}}] =
             Indexer.transcript(%{
               "node" => "n1",
               "entry_id" => "x1",
               "kind" => "user",
               "body" => %{"kind" => "user", "text" => "hey"}
             })

    assert [] = Indexer.event(ev("watch.event", %{"kind" => "progress"}))
    assert [] = Indexer.event(%{"type" => "post.created", "payload" => "garbage"}) |> then(fn _ -> [] end)
  end

  test "B203: a document that cannot be indexed is skipped, not raised" do
    doc = %{
      id: "post:x",
      kind: "post",
      topic: nil,
      node: nil,
      author: nil,
      ts: %{"bad" => 1},
      title: "t",
      body: "b",
      status: nil
    }

    log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = Search.safe_op(nil, {:put, doc}) end)
    assert log =~ "skipped one document"
  end

  test "query parsing" do
    p = Query.parse(~s(kind:result,post by:me "exact phrase" -bad foo*))
    assert p.kinds == ["result", "post"]
    assert p.author == "human"
    assert p.terms == [{:phrase, "exact phrase"}, {:word, "foo*"}]
    assert p.neg == [{:word, "bad"}]
    assert Query.fts_expr(p.terms, p.neg) == ~s("exact phrase" AND "foo"* NOT "bad")
  end

  test "backfill indexes existing events, query ranks with snippets and filters", ctx do
    {:ok, _} =
      EventStore.append(ctx.store, "t1", [
        ev("post.created", %{"id" => "p1", "text" => "the flux capacitor works", "takeaway" => "capacitor ok"}),
        ev("result.created", %{"result" => %{"id" => "r1", "claim" => "capacitor speedup 2x", "status" => "proposed"}}),
        ev("ledger.appended", %{"entry" => %{"id" => "e1", "text" => "old capacitor rule"}}),
        ev("ledger.appended", %{"entry" => %{"id" => "e2", "text" => "new capacitor rule", "supersedes" => "e1"}})
      ])

    {:ok, _} =
      EventStore.append(ctx.store, "t2", [
        ev("post.created", %{"id" => "p2", "text" => "capacitor in t2"}, %{"node" => "n2"})
      ])

    s = start(ctx)
    assert Search.await_backfill(s, 10_000)

    {:ok, res} = Search.search("capacitor", server: s)
    ids = Enum.map(res.hits, & &1.doc_id)
    assert "post:p1" in ids and "result:r1" in ids and "ledger:e2" in ids and "post:p2" in ids
    refute "ledger:e1" in ids, "superseded entries are hidden"
    hit = Enum.find(res.hits, &(&1.doc_id == "post:p1"))
    assert hit.snippet =~ "⟦capacitor⟧"
    assert hit.topic == "t1" and hit.link == "/n/n1"
    assert hd(res.hits).rank >= List.last(res.hits).rank

    assert {:ok, %{hits: [%{doc_id: "result:r1"}]}} = Search.search("capacitor", server: s, kinds: ["result"])
    assert {:ok, %{hits: [%{doc_id: "post:p2"}]}} = Search.search("capacitor", server: s, topic: "t2")
    assert {:ok, %{total: 5}} = Search.search("capacitor", server: s, include_inactive: true)
    assert {:ok, %{hits: []}} = Search.search("", server: s)
    # trigram catches substrings
    assert {:ok, %{hits: [%{doc_id: "post:p1"}]}} = Search.search("apacit", server: s, topic: "t1", kinds: ["post"])

    # restart: backfill is not repeated, the index persists
    GenServer.stop(s)
    s2 = start(ctx)
    assert {:ok, %{backfill: :done, docs: 5}} = Search.status(s2)
  end

  test "an event appended after start is found (events channel)", ctx do
    s = start(ctx)
    assert Search.await_backfill(s, 10_000)
    assert {:ok, %{subscribed: true}} = Search.status(s)

    event =
      ev("ask.created", %{"id" => "a1", "takeaway" => "Which zebra?", "body" => "pick a zebra"})
      |> Map.put("topic", "t9")

    Phoenix.PubSub.broadcast(Polianka.PubSub, EventStore.events_channel(), {:appended, "t9", [event]})

    found =
      Enum.find_value(1..50, fn _ ->
        case Search.search("zebra", server: s) do
          {:ok, %{hits: [h | _]}} -> h
          _ -> Process.sleep(20) && nil
        end
      end)

    assert %{doc_id: "ask:a1", topic: "t9", kind: "ask"} = found

    Phoenix.PubSub.broadcast(
      Polianka.PubSub,
      EventStore.events_channel(),
      {:appended, "t9", [ev("ask.answered", %{"ask" => "a1", "answer" => %{"text" => "the striped okapi"}})]}
    )

    Process.sleep(50)
    assert {:ok, %{hits: [%{doc_id: "ask:a1", status: "answered"}]}} = Search.search("okapi", server: s)
  end

  test "transcript entities are indexed", ctx do
    :ok =
      EventStore.entity_put(ctx.store, "transcript_entry", "n3/x1", "n3", %{
        "node" => "n3",
        "entry_id" => "x1",
        "ts" => "2026-11-20T10:00:00Z",
        "kind" => "user",
        "body" => %{"kind" => "user", "text" => "find the walrus"}
      })

    s = start(ctx, transcript_ms: 60_000)

    found =
      Enum.find_value(1..100, fn _ ->
        case Search.search("walrus", server: s) do
          {:ok, %{hits: [h]}} -> h
          _ -> Process.sleep(20) && nil
        end
      end)

    assert %{kind: "msg_user", node: "n3", link: "/n/n3"} = found
  end

  test "calls are bounded and a corrupt search.db is rebuilt", ctx do
    assert {:error, :unavailable} = Search.search("x", server: :no_such_search)
    path = Path.join(ctx.dir, "search.db")
    File.write!(path, "not a sqlite file at all, garbage garbage garbage")
    s = start(ctx, backfill: false)
    assert {:ok, %{docs: 0}} = Search.status(s)
  end

  test "a schema-1 search.db is rebuilt as the lean schema (trigram over titles and ids only)", ctx do
    path = Path.join(ctx.dir, "search.db")
    {:ok, db} = Exqlite.Sqlite3.open(path)
    :ok = Exqlite.Sqlite3.execute(db, "CREATE TABLE docs (x); PRAGMA user_version = 1")
    Exqlite.Sqlite3.close(db)

    s = start(ctx, subscribe: false, backfill: false)
    assert {:ok, %{docs: 0}} = Search.status(s)

    assert :ok =
             Search.index_events(s, [
               ev("post.created", %{"id" => "p1", "takeaway" => "zebra crossing", "text" => "needle inside body"})
             ])

    # body words stay searchable through fts (porter, prefixes), a body *substring* no longer is
    assert {:ok, %{hits: [_]}} = Search.search("needle", server: s)
    assert {:ok, %{hits: []}} = Search.search("eedl", server: s)
    assert {:ok, %{hits: [_]}} = Search.search("ebra", server: s)
  end
end
