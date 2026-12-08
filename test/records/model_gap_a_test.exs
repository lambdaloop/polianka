defmodule Polianka.Records.ModelGapATest do
  @moduledoc """
  Where the code differed from quint/recs.qnt (verify-model-a, dev/sessions/records-build/build/verify-model-a.md).
  Each test asserts what the model does.
  """
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Requests, Store}
  alias Polianka.TestWait
  alias Polianka.TopicLink.HomeRec

  @k "session_settings"

  # QUARANTINE (recs.qnt L24, failStarts in the durable machine store, kept by nodeRestart L409): the count of
  # failed attempts survives a restart. Runner keeps crash counts in its process state (runner.ex L98, L319).
  test "crash count survives a runner restart" do
    s = start_store(:event_store)
    fake = new_fake()
    crash(fake, {@k, "bad"}, 10)
    {:ok, _} = Store.want(s, "lili", @k, "bad", topic: "t1", owner: "node:t1", data: %{"x" => 1})

    opts = [fake: fake, max_crashes: 3, retry_ms: 600_000, sweep_on_start: true]
    start_runner(s, Keyword.put(opts, :id, :r1))
    TestWait.until(fn -> match?(%{reason: "crashed (1/3)" <> _}, Store.get(s, @k, "bad", "seen")) end)
    :ok = stop_supervised(:r1)
    before = Store.get(s, @k, "bad", "seen").seq

    start_runner(s, Keyword.put(opts, :id, :r2))
    TestWait.until(fn -> Store.get(s, @k, "bad", "seen").seq != before end)

    assert Store.get(s, @k, "bad", "seen").reason =~ "crashed (2/3)"
  end

  # Same for a request: the count is kept in the request's own data, so a restart continues it and the request
  # still fails after max_crashes in all.
  test "a request's crash count survives a runner restart" do
    s = start_store(:event_store)
    fake = new_fake()
    crash(fake, {"message", "m"}, 10)
    {:ok, _} = Store.request(s, "lili", "message", "m", topic: "t1", owner: "node:t1", data: %{"text" => "hi"})

    opts = [fake: fake, max_crashes: 3, retry_ms: 600_000, sweep_on_start: true]
    start_runner(s, Keyword.put(opts, :id, :r1))
    TestWait.until(fn -> Store.get(s, "message", "m", "request").data["runner_crashes"] == 1 end)
    :ok = stop_supervised(:r1)

    start_runner(s, Keyword.put(opts, :id, :r2))
    TestWait.until(fn -> Store.get(s, "message", "m", "request").data["runner_crashes"] == 2 end)
    :ok = stop_supervised(:r2)

    start_runner(s, Keyword.put(opts, :id, :r3))
    r = await_request_state(s, "message", "m", "failed")
    assert r.reason =~ "quarantined after 3 crashes"
    assert r.data["text"] == "hi"
  end

  # QUARANTINE / EXPECT (recs.qnt L252-259: failStarts and expect live until follow or appear). The runner's
  # crash quarantine replaces the seen data with %{"crashes" => n} (runner.ex L348-359), so a reconciler's
  # durable notes (sandbox fail_starts, expect) are lost; crash_seen (L338-344) keeps them.
  test "crash quarantine keeps the reconciler's seen data" do
    s = start_store(:event_store)
    fake = new_fake()
    {:ok, _} = Store.want(s, "lili", @k, "q", topic: "t1", owner: "node:t1", data: %{"x" => 1})
    note = %{"fail_starts" => 1, "expect" => 123}

    {:ok, _} =
      Store.see(s, "node:t1", @k, "q", seen_version: 0, state: "pending", reason: "starting", data: note)

    crash(fake, {@k, "q"}, 3)
    start_runner(s, fake: fake, max_crashes: 3, retry_ms: 20, sweep_on_start: true)

    seen = await_seen(s, @k, "q", 1)
    assert seen.state == "quarantined"
    assert seen.data["fail_starts"] == 1
    assert seen.data["expect"] == 123
  end

  # ENDING_STATE / c10 rule 8 (recs.qnt canPruneCancel L403: ending and not pruned -> cancelled). topic_home is a
  # hub-home kind: its ending reaches the topic store as a copy; the topic's home closes the open requests,
  # children first, before it writes seen "gone".
  test "the home closes the topic's open requests when the topic ends" do
    hub = start_store(:conn)
    topic = start_store(:conn)

    {:ok, _} = Requests.submit(topic, "lili", "prune", "t1:tree", topic: "t1", data: %{"name" => "tree"})
    {:ok, _} = Store.want(hub, "lili", "topic_home", "t1", topic: "t1", owner: "node:t1", data: %{"home" => "m1"})
    {:ok, _} = Store.finish(hub, "lili", "topic_home", "t1", "topic closed")

    ending = Store.get(hub, "topic_home", "t1", "wanted")
    assert ending.state == "ending"
    {:ok, _} = Store.write(topic, "copy:hub", [{:copy, ending}])

    home_pass(topic, "m1")

    assert %{state: "gone"} = Store.get(topic, "topic_home", "t1", "seen")
    assert %{state: "cancelled", reason: "cancelled: topic closed"} = Store.get(topic, "prune", "t1:tree", "request")
  end

  test "the home closes the topic's open requests when the topic closes, never one filed after the close" do
    topic = start_store(:conn)

    {:ok, _} = Requests.submit(topic, "lili", "prune", "t1:tree", topic: "t1", data: %{"name" => "tree"})
    {:ok, _} = Store.want(topic, "lili", "topic_home", "t1", topic: "t1", owner: "node:t1", data: %{"home" => "m1"})
    home_pass(topic, "m1")
    {:ok, _} = Requests.submit(topic, "lili", "prune", "t1:mid", topic: "t1", data: %{"name" => "mid"})
    assert %{state: "new", data: %{"parent_v" => 1}} = Store.get(topic, "prune", "t1:mid", "request")

    :ok = HomeRec.close(topic, "lili", "t1")
    home_pass(topic, "m1")

    assert %{state: "closed"} = Store.get(topic, "topic_home", "t1", "seen")
    assert %{state: "cancelled", reason: "cancelled: topic closed"} = Store.get(topic, "prune", "t1:tree", "request")
    assert %{state: "cancelled", reason: "cancelled: topic closed"} = Store.get(topic, "prune", "t1:mid", "request")

    # the hub reopened the topic but the open copy has not arrived: a request filed now is never cancelled,
    # neither at submit nor by the home's next pass over the old close
    {:ok, _} = Requests.submit(topic, "lili", "prune", "t1:late", topic: "t1", data: %{"name" => "late"})
    assert %{state: "new"} = Store.get(topic, "prune", "t1:late", "request")
    home_pass(topic, "m1")
    assert %{state: "new"} = Store.get(topic, "prune", "t1:late", "request")

    # the open copy arrives: requests filed now are new too
    :ok = HomeRec.open(topic, "lili", "t1")
    home_pass(topic, "m1")
    {:ok, _} = Requests.submit(topic, "lili", "prune", "t1:again", topic: "t1", data: %{"name" => "again"})
    assert %{state: "new"} = Store.get(topic, "prune", "t1:late", "request")
    assert %{state: "new"} = Store.get(topic, "prune", "t1:again", "request")
  end

  # one idle HomeRec pass on host `me`, as the topic node's runner does it
  defp home_pass(store, me) do
    pair = Store.pair(store, "topic_home", "t1")
    {_action, result} = HomeRec.decide(pair, %{daemons: 0, starting: 0, child: false}, me)
    {:ok, _} = HomeRec.finish(pair, result, %{store: store, writer: "node:t1", key: {"topic_home", "t1"}})
  end
end
