defmodule Polianka.Records.ModelGapATest do
  @moduledoc """
  Where the code differs from quint/recs.qnt (verify-model-a, dev/sessions/records-build/build/verify-model-a.md).
  Each test asserts what the model does; they fail on the current code. Excluded by default (`:known_gap`), run
  with `mix test --only known_gap`.
  """
  use ExUnit.Case, async: true

  @moduletag :capture_log
  @moduletag :known_gap

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Requests, Store}
  alias Polianka.TestWait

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
  # hub-home kind: its ending reaches the topic store only as a copy, and the copy op (rules.ex L212-220) closes
  # nothing; Requests.close_topic/5 has no caller.
  test "an ending topic_home copied into the topic store cancels the topic's open requests" do
    hub = start_store(:conn)
    topic = start_store(:conn)

    {:ok, _} = Requests.submit(topic, "lili", "prune", "t1:tree", topic: "t1", data: %{"name" => "tree"})
    {:ok, _} = Store.want(hub, "lili", "topic_home", "t1", topic: "t1", owner: "node:t1", data: %{"home" => "m1"})
    {:ok, _} = Store.finish(hub, "lili", "topic_home", "t1", "topic closed")

    ending = Store.get(hub, "topic_home", "t1", "wanted")
    assert ending.state == "ending"
    {:ok, _} = Store.write(topic, "copy:hub", [{:copy, ending}])

    assert Store.get(topic, "topic_home", "t1", "wanted").state == "ending"
    assert %{state: "cancelled"} = Store.get(topic, "prune", "t1:tree", "request")
  end
end
