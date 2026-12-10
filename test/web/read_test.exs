defmodule PoliankaWeb.ReadTest do
  use ExUnit.Case, async: false
  alias Polianka.Records.Store
  alias PoliankaWeb.{Read, Fixtures}

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    {:ok, Fixtures.seed_topic()}
  end

  test "imported topic starts on demand and lists", c do
    assert Polianka.Topic.whereis(c.topic) == nil
    assert {:ok, %{topic: t, sessions: ss, manager: m}} = Read.topic(c.topic)
    assert t["id"] == c.topic and m == c.root
    assert Enum.map(ss, & &1["id"]) |> Enum.sort() == Enum.sort([c.root, c.child])
    assert {:ok, list} = Read.topics()
    assert Enum.any?(list, &(&1.id == c.topic and &1.root_session == c.root and not &1.loading))
  end

  test "unknown topic and node are not_found" do
    assert {:error, :not_found} = Read.topic("t_nope")
    assert {:error, :not_found} = Read.node("s_nope")
  end

  test "node, asks, feed, results, ledger, watches", c do
    assert {:ok, %{"model" => "openai/gpt"}} = Read.node(c.child)
    assert {:ok, open} = Read.open_asks(c.child)
    assert Enum.sort(Enum.map(open, & &1["id"])) == Enum.sort([c.ask, c.access_ask])
    assert {:ok, [_, _]} = Read.asks(c.topic, state: "open")
    assert {:ok, %{items: items}} = Read.feed(c.topic)
    assert Enum.any?(items, &(&1["id"] == c.post))
    assert {:ok, [%{"id" => rid}]} = Read.results(c.topic)
    assert rid == c.result
    assert {:ok, [%{"id" => lid}]} = Read.ledger(c.topic)
    assert lid == c.ledger
    assert {:ok, [%{"id" => wid}]} = Read.watches(c.topic)
    assert wid == c.watch
    assert {:ok, %{report: nil, blocks: []}} = Read.report(c.child)
  end

  # issues.md research row R2 ("where are we"): a watch's status on the page comes from its seen record
  test "R2 watch status is the seen record's, also when the projection disagrees", c do
    store = Polianka.Topic.store_name()
    {:ok, [w]} = Read.watches(c.topic)
    assert w["state"] == "active"

    {:ok, _} =
      Store.want(store, "session:#{c.child}", "watch", c.watch,
        topic: c.topic,
        owner: "node:#{c.topic}",
        data: %{}
      )

    {:ok, _} =
      Store.see(store, "node:#{c.topic}", "watch", c.watch,
        seen_version: 1,
        state: "failed",
        reason: "exit 1",
        data: %{"ended" => true}
      )

    assert {:ok, [%{"state" => "failed", "end_reason" => "exit 1"}]} = Read.watches(c.topic)
    assert [%{"badge" => "FAILED", "alert" => true}] = PoliankaWeb.Read.Jobs.watches(elem(Read.watches(c.topic), 1))
    assert {:ok, %{watches: [%{"state" => "failed"}]}} = Read.report(c.child)
  end

  test "topic sessions carry their latest post/result takeaway", c do
    ev =
      Fixtures.ev(c.child, "post.created", %{
        "id" => "p_last",
        "node" => c.child,
        "takeaway" => "Latest news",
        "text" => "x",
        "level" => "info"
      })
      |> Map.put("takeaway", "Latest news\nmore")

    {:ok, _} = Read.topic(c.topic)
    {:ok, _} = Polianka.Topic.append(c.topic, [ev])
    {:ok, %{sessions: ss}} = Read.topic(c.topic)
    child = Enum.find(ss, &(&1["id"] == c.child))
    assert child["last_update"] =~ "Latest news"
  end

  test "transcript pages by ord cursor", c do
    assert {:ok, %{entries: e, cursor: cur}} = Read.transcript(c.child, limit: 2)
    assert Enum.map(e, & &1["ord"]) == [4, 5] and cur == 4
    assert {:ok, %{entries: e2, cursor: cur2}} = Read.transcript(c.child, limit: 2, before: cur)
    assert Enum.map(e2, & &1["ord"]) == [2, 3] and cur2 == 2
    assert {:ok, %{entries: [%{"ord" => 1}], cursor: nil}} = Read.transcript(c.child, limit: 2, before: cur2)
  end

  test "models of an offline topic: empty list with error", c do
    assert {:ok, %{models: [], current: "openai/gpt", error: err}} = Read.models(c.child, refresh: true)
    assert is_binary(err)
  end

  test "topic server broadcasts {:events, evs}", c do
    {:ok, _} = Read.topic(c.topic)
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topic:" <> c.topic)
    {:ok, _} = Polianka.Topic.append(c.topic, [Fixtures.ev(c.child, "session.status", %{"status" => "idle"})])
    assert_receive {:events, [%{"type" => "session.status"}]}, 1_000
  end

  test "media, feed kinds, result node_name, report title", c do
    assert {:ok, [%{"name" => "plot.png", "mime" => "image/png", "url" => "/blob/" <> _, "result_id" => rid}]} =
             Read.media(c.topic)

    assert rid == c.result
    assert {:ok, %{items: items}} = Read.feed(c.topic)
    assert Enum.any?(items, &(&1["kind"] == "result" and &1["claim"] == "It works"))
    assert {:ok, [%{"node_name" => "worker"}]} = Read.results(c.topic)
    assert {:ok, %{title: nil, summary: nil}} = Read.report(c.child)
  end

  test "topics broadcast on on-demand start and append", c do
    Phoenix.PubSub.subscribe(Polianka.PubSub, "topics")
    {:ok, _} = Read.topic(c.topic)
    assert_receive {:topics_changed}, 1_000
  end

  test "a fold announces its tables on table_folds and no longer rebroadcasts the topic list", c do
    {:ok, _} = Read.topic(c.topic)
    tid = c.topic
    # "topics" is global (any topic coming up broadcasts on it), so watch only this topic's processes, once the
    # trailing broadcast of its own start has gone out
    pids = Enum.reject([Polianka.Topic.whereis(tid), Polianka.Topic.Writer.whereis(tid)], &is_nil/1)
    Polianka.TestWait.until(fn -> not Enum.any?(pids, &start_pending?/1) end)
    Enum.each(pids, &:erlang.trace(&1, true, [:send]))
    on_exit(fn -> Enum.each(pids, &trace_off/1) end)
    Phoenix.PubSub.subscribe(Polianka.PubSub, "table_folds")
    {:ok, _} = Polianka.Topic.append(tid, [Fixtures.ev(c.child, "session.status", %{"status" => "idle"})])
    assert_receive {:table_folded, ^tid, seq, tables, keys}, 1_000
    assert is_integer(seq) and is_list(tables) and tables != []
    assert keys == :many or is_list(keys)
    refute_receive {:trace, _, :send, {:topics_changed}, _}, 1_200
  end

  defp start_pending?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, d} -> Keyword.get(d, :topics_changed_pending, false)
      nil -> false
    end
  end

  defp trace_off(pid) do
    if Process.alive?(pid), do: :erlang.trace(pid, false, [:send])
  end

  test "topic list survives a stuck store: last good ids, stale summaries, never empty", c do
    :ets.delete(:polianka_web_page_cache, {Read, :topic_ids})
    assert {:ok, list} = Read.topics()
    assert Enum.any?(list, &(&1.id == c.topic))
    [{key, {tids, _}}] = :ets.lookup(:polianka_web_page_cache, {Read, :topic_ids})
    :ets.insert(:polianka_web_page_cache, {key, {tids, System.monotonic_time(:millisecond) - 120_000}})
    store = Process.whereis(Polianka.Topic.store_name())
    :ok = :sys.suspend(store)

    try do
      {us, r} = :timer.tc(fn -> Read.topics(timeout: 200) end)
      assert {:ok, list2} = r
      assert Enum.any?(list2, &(&1.id == c.topic))
      assert us < 2_000_000
    after
      :sys.resume(store)
    end
  end

  test "J62: a runtime_info push marks the session's catalog stale, at most every 5 s" do
    nid = "j62-#{System.unique_integer([:positive])}"
    key = {:models_stale, nid}
    PoliankaWeb.Read.models_stale(nid)
    [{_, at}] = :ets.lookup(:polianka_models_cache, key)
    assert is_integer(at)
    PoliankaWeb.Read.models_stale(nid)
    assert [{_, ^at}] = :ets.lookup(:polianka_models_cache, key)
    :ets.delete(:polianka_models_cache, key)
  end

  test "B066: the model catalog cache is a bounded ETS table, not persistent_term keys per session" do
    before = :persistent_term.info().count
    for i <- 1..50, do: PoliankaWeb.Read.models_stale("b066-#{i}-#{System.unique_integer([:positive])}")
    assert :persistent_term.info().count == before
  end
end
