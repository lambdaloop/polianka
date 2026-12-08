defmodule Polianka.Records.VerifyModelBTest do
  @moduledoc """
  Gaps between the code and the Quint model `quint/recs.qnt` found by the part B check
  (`dev/sessions/records-build/build/verify-model-b.md`), now fixed. Each test asserts the model's behaviour.
  """
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit, only: [start_store: 1, start_runner: 2, await_request_state: 5]

  alias Polianka.Records.D2.WakeReconciler
  alias Polianka.Records.{Requests, Store}
  alias Polianka.Records.Requests.Prune
  alias Polianka.Watches.Core

  @node "node:t1"

  defp wake(store, id, data) do
    {:ok, r} = Store.request(store, @node, "wake", id, topic: "t1", owner: @node, data: data)
    r
  end

  defp step(store, r), do: WakeReconciler.reconcile(Store.get(store, "wake", r.id, "request"), nil, %{store: store})

  defp message(store, wid), do: Store.get(store, "message", WakeReconciler.message_id(wid), "request")

  defp deliver(store, wid) do
    mid = WakeReconciler.message_id(wid)
    for s <- ~w(accepted running done), do: {:ok, _} = Store.advance(store, @node, "message", mid, s, %{reason: s})
  end

  # WAKE_RECORD / mgrRead (recs.qnt L121-123, L334-337): a wake record reaches its session. A wake naming a
  # session is handed as one `message` request (id `wake:<wake id>`) and is done once that message was delivered.
  test "WAKE_RECORD: a watch-end wake is handed to its session as one message and done when delivered" do
    store = start_store(:event_store)
    w = wake(store, "watch:w1:v1:failed", %{"session" => "s1", "line" => "watch job: failed — Traceback"})

    assert {:advance, "running", _} = step(store, w)
    m = message(store, w.id)
    assert m.data["sid"] == "s1"
    assert m.data["cmd"]["cmd_id"] == "wake:watch:w1:v1:failed"
    assert m.data["cmd"]["rpc"]["message"] =~ "watch job: failed"

    # a second pass writes nothing new and waits for the delivery
    assert :unchanged = step(store, w)
    deliver(store, w.id)
    assert {:advance, "done", _} = step(store, w)
  end

  # recs.qnt reqdone/landed/prunedone -> wake: a submitter that stopped waiting asks for a wake at the end, which is
  # handed only once the request is final and names its outcome.
  test "a wake for a request's end waits for the request and then names the outcome" do
    store = start_store(:event_store)
    {:ok, _} = Prune.submit(store, "session:s1", "t1", "p1", %{"session" => "s1"})
    {:ok, w} = Requests.wake_when_final(store, "session:s1", {"prune", "t1:p1"}, "t1", "s1")
    assert {:ok, ^w} = Requests.wake_when_final(store, "session:s1", {"prune", "t1:p1"}, "t1", "s1")

    assert :unchanged = step(store, w)
    assert message(store, w.id) == nil

    {:ok, _} = Requests.result(store, @node, {"prune", "t1:p1"}, "failed", %{}, "worktree has uncommitted files")
    assert {:advance, "running", _} = step(store, w)
    assert message(store, w.id).data["cmd"]["rpc"]["message"] =~ "prune p1: failed (worktree has uncommitted files)"
  end

  # c12 / prompt rule K2 (records/wake_digest/new.md): the wake is a digest with a fixed shape.
  test "c12: a wake message is the digest: since your last turn, open, waiting on you" do
    store = start_store(:event_store)
    {:ok, _} = Prune.submit(store, "session:s1", "t1", "p2", %{"session" => "s1"})
    _older = wake(store, "land:l1", %{"session" => "s1", "line" => "land a: done"})
    w = wake(store, "watch:w2:v1:done", %{"session" => "s1", "line" => "watch train: done"})

    assert {:advance, "running", _} = step(store, w)
    text = message(store, w.id).data["cmd"]["rpc"]["message"]

    assert text ==
             "Since your last turn:\n- watch train: done\n\nOpen:\n- prune p2: new\n\nWaiting on you:\n- land a: done"
  end

  # recs.qnt pruneEnd/pruneCancel (L400-406): the end of a prune wakes the manager (wake id 23), like land does
  # (`Requests.wake_manager/3`, called from records/requests/prune.ex finish/3).
  test "prune: a finished prune request writes a wake for the manager" do
    store = start_store(:event_store)

    start_runner(store, reconciler: Prune, kinds: ["prune"], state: %{store: store}, owner: "node:t1")

    gone = Path.join(System.tmp_dir!(), "vmb_gone_#{System.unique_integer([:positive])}")

    {:ok, _} = Prune.submit(store, "session:s1", "t1", "p1", %{"path" => gone, "session" => "s1", "manager" => "s1"})

    assert %{state: "done"} = await_request_state(store, "prune", "t1:p1", "done", 5_000)
    Polianka.TestWait.until(fn -> Store.get(store, "wake", "prune:t1:p1", "request") end)
    assert Store.get(store, "wake", "prune:t1:p1", "request").data["line"] =~ "prune p1: done"
  end

  # WATCH_RULES (recs.qnt watch L374-383): a watch that ended for any reason wakes its owner. The default wake_on
  # (watches/core.ex:326) omits "broken" (step.ex:190) and "unmatched" (step.ex:225), so those ends are silent.
  test "WATCH_RULES: the default wake_on wakes on broken and unmatched ends" do
    s = Core.normalize(%{name: "job", check: "squeue", done_when: %{regex: "DONE"}, wake: "check results", every: 60})
    assert "broken" in s["wake_on"]
    assert "unmatched" in s["wake_on"]
  end
end
