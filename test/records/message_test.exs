defmodule Polianka.Records.MessageTest.Fake do
  @moduledoc false
  # The fake session: plays `Polianka.Session.Server.Sends` (a claim per cmd id) and the edge's unattached memory.
  import Polianka.Records.ReconcilerKit, only: [start_runner: 2]

  alias Polianka.Records.{Message, Switch}

  @k "message"

  def session do
    {:ok, sess} =
      Agent.start(fn ->
        %{attached: true, got: %{}, tries: %{}, hands: [], queued: [], fail: MapSet.new(), refuse: MapSet.new()}
      end)

    sess
  end

  def hand(sess) do
    fn r ->
      Agent.get_and_update(sess, fn st ->
        st = %{st | hands: st.hands ++ [r.id]}

        cond do
          MapSet.member?(st.refuse, r.id) -> {{:refused, "unknown session"}, st}
          MapSet.member?(st.fail, r.id) -> {{:error, "session gone"}, st}
          st.attached -> {{:ok, %{"accepted" => true}}, claim(st, r.id)}
          true -> {{:ok, %{"queued" => true, "reason" => "topic_not_running"}}, %{st | queued: st.queued ++ [r.id]}}
        end
      end)
    end
  end

  # sends.ex claim_send: one turn per cmd id, ever (`tries` counts claims, so a second claim would show)
  def claim(st, id),
    do: %{st | got: Map.put_new(st.got, id, 1), tries: Map.update(st.tries, id, 1, &(&1 + 1))}

  def delivered?(sess), do: fn r -> Agent.get(sess, &Map.has_key?(&1.got, r.id)) end

  def attach(sess),
    do: Agent.update(sess, fn st -> Enum.reduce(st.queued, %{st | attached: true, queued: []}, &claim(&2, &1)) end)

  def detach(sess), do: Agent.update(sess, &%{&1 | attached: false})
  def lose_memory(sess), do: Agent.update(sess, &%{&1 | queued: []})
  def turns(sess, id), do: Agent.get(sess, &Map.get(&1.got, id, 0))
  def tries(sess, id), do: Agent.get(sess, &Map.get(&1.tries, id, 0))
  def hands(sess), do: Agent.get(sess, & &1.hands)

  def runner(s, sess, extra \\ []) do
    state = Map.merge(%{store: s, hand: hand(sess), delivered?: delivered?(sess), rehand_ms: 200}, Map.new(extra))
    start_runner(s, reconciler: Message, kinds: [@k], state: state, owner: "node:t1", id: extra[:id] || make_ref())
  end

  def put_msg(s, id, data \\ %{}, opts \\ []) do
    cmd = %{"op" => "rpc", "rpc" => %{"type" => "prompt", "message" => "hi #{id}"}, "session" => "a"}
    data = Map.merge(Message.data_of_command(cmd), data)
    {:ok, r} = Message.send(s, opts[:writer] || "lili", "t1", id, data, opts)
    r
  end

  def mode(s, m), do: {:ok, _} = Switch.set(s, "lili", @k, "t1", m)
end

defmodule Polianka.Records.MessageTest do
  @moduledoc """
  Lane D1 `message` kind on the shared reconciler kit: a fake session plays `Polianka.Session.Server.Sends`
  (a claim per cmd id, so the model gets an id at most once) and the edge's unattached memory (`st.refused`).
  Properties checked: NeverRefused, DraftOnlyOnAccept, NotSentMeansNotSent, StatusTruthful, AtMostOnceToModel,
  SendsDelivered, PageSaysDelivered, order per session, REQ_FIRST across a runner restart, shadow and old modes.
  """
  use ExUnit.Case, async: true
  alias Polianka.Test.D1Monitors

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Message, Runner, Shadow, Store}
  alias Polianka.Records.MessageTest.Fake

  import Fake

  @k "message"

  setup do
    s = start_store(:event_store)
    sess = Fake.session()
    on_exit(fn -> Process.alive?(sess) && Agent.stop(sess) end)
    %{store: s, sess: sess}
  end

  defp eventually(f, n \\ 100) do
    cond do
      f.() -> true
      n == 0 -> false
      true -> Process.sleep(20) && eventually(f, n - 1)
    end
  end

  # ---- tests ----

  test "new: stored at once, then delivered once and the page says delivered", %{store: s, sess: sess} do
    mode(s, "new")
    r = put_msg(s, "m1")
    assert Message.status(r) == "queued"
    runner(s, sess)
    done = await_request_state(s, @k, "m1", "done")
    assert done.reason == "delivered"
    assert Message.status(done) == "delivered"
    assert turns(sess, "m1") == 1 and tries(sess, "m1") == 1
    assert D1Monitors.violations(s) == []
  end

  test "old: the runner leaves the record alone", %{store: s, sess: sess} do
    put_msg(s, "m1")
    %{runner: run} = runner(s, sess)
    :ok = Runner.pull(run)
    Process.sleep(150)
    assert %{state: "new"} = Store.get(s, @k, "m1", "request")
    assert hands(sess) == []
    assert D1Monitors.violations(s) == []
  end

  test "a repeat of the same id adds nothing, another writer cannot take the id", %{store: s} do
    a = put_msg(s, "m1")
    assert put_msg(s, "m1").version == a.version
    assert {:error, :id_taken} = Message.send(s, "hub", "t1", "m1", %{"cmd" => %{}})
    assert [_] = Store.list(s, kinds: [@k])
    assert D1Monitors.violations(s) == []
  end

  test "unattached session: never refused, never failed, delivered on attach (NeverRefused)", %{store: s, sess: sess} do
    mode(s, "new")
    detach(sess)
    put_msg(s, "m1")
    runner(s, sess)
    r = await_reason(s, "m1", "waiting")
    assert r.state == "running" and Message.status(r) == "sending"
    assert turns(sess, "m1") == 0
    attach(sess)
    assert %{state: "done"} = await_request_state(s, @k, "m1", "done")
    assert turns(sess, "m1") == 1
    assert D1Monitors.violations(s) == []
  end

  test "lost edge memory while unattached is repaired by a re-hand, still one turn", %{store: s, sess: sess} do
    mode(s, "new")
    detach(sess)
    put_msg(s, "m1")
    runner(s, sess)
    await_reason(s, "m1", "waiting")
    lose_memory(sess)
    Agent.update(sess, &%{&1 | attached: true})
    assert %{state: "done"} = await_request_state(s, @k, "m1", "done")
    assert turns(sess, "m1") == 1
    assert length(hands(sess)) >= 2
    assert D1Monitors.violations(s) == []
  end

  test "messages to one session go in send order, a steer does not wait", %{store: s, sess: sess} do
    mode(s, "new")
    put_msg(s, "b", %{"at" => 2})
    put_msg(s, "a", %{"at" => 1})
    put_msg(s, "z", %{"at" => 3, "op" => "steer"})
    runner(s, sess)
    for id <- ~w(a b z), do: await_request_state(s, @k, id, "done")
    h = hands(sess)
    assert Enum.find_index(h, &(&1 == "a")) < Enum.find_index(h, &(&1 == "b"))
    assert D1Monitors.violations(s) == []
  end

  test "expired before it was taken: failed with the reason, the model never got it", %{store: s, sess: sess} do
    mode(s, "new")
    put_msg(s, "m1", %{}, deadline_ms: System.os_time(:millisecond) - 1)
    runner(s, sess)
    r = await_request_state(s, @k, "m1", "failed")
    assert r.reason =~ "expired"
    assert turns(sess, "m1") == 0 and hands(sess) == []
    assert D1Monitors.violations(s) == []
  end

  test "a hand the session refuses is failed with the reason (NotSentMeansNotSent)", %{store: s, sess: sess} do
    mode(s, "new")
    Agent.update(sess, &%{&1 | refuse: MapSet.new(["m1"])})
    put_msg(s, "m1")
    runner(s, sess)
    r = await_request_state(s, @k, "m1", "failed")
    assert r.reason =~ "not delivered: unknown session"
    assert turns(sess, "m1") == 0
    assert D1Monitors.violations(s) == []
  end

  test "a hand that cannot reach the session is retried, never failed, then delivered once", %{store: s, sess: sess} do
    mode(s, "new")
    Agent.update(sess, &%{&1 | fail: MapSet.new(["m1"])})
    put_msg(s, "m1")
    runner(s, sess)
    assert eventually(fn -> length(hands(sess)) >= 2 end)
    assert %{state: "running", reason: "hand failed, retrying: session gone"} = Store.get(s, @k, "m1", "request")
    Agent.update(sess, &%{&1 | fail: MapSet.new()})
    assert %{state: "done"} = await_request_state(s, @k, "m1", "done")
    assert turns(sess, "m1") == 1
    assert D1Monitors.violations(s) == []
  end

  test "shadow: the old path delivering twice is a logged shadow diff", %{store: s, sess: sess} do
    mode(s, "shadow")
    Shadow.reset(@k, "t1")
    put_msg(s, "m1", %{"shadow" => true})
    runner(s, sess, delivered?: fn _ -> 2 end)
    assert %{data: %{"model_got" => 2}} = await_request_state(s, @k, "m1", "done")
    assert Shadow.report(@k, "t1").differ >= 1
    assert [_ | _] = D1Monitors.violations(s)
  end

  test "running is written before the hand: a restart re-hands, the model gets it once", %{store: s, sess: sess} do
    mode(s, "new")
    # the first runner takes it (running), then dies before handing
    Agent.update(sess, &%{&1 | fail: MapSet.new(["m1"])})
    put_msg(s, "m1")
    {:ok, _} = Store.advance(s, "node:t1", @k, "m1", "accepted")
    {:ok, _} = Store.advance(s, "node:t1", @k, "m1", "running", %{reason: "taken"})
    Agent.update(sess, &%{&1 | fail: MapSet.new()})
    runner(s, sess)
    assert %{state: "done"} = await_request_state(s, @k, "m1", "done")
    assert turns(sess, "m1") == 1
    assert D1Monitors.violations(s) == []
  end

  test "shadow: the old path delivers, the record follows without handing", %{store: s, sess: sess} do
    mode(s, "shadow")
    put_msg(s, "m1", %{"shadow" => true})
    runner(s, sess)
    Process.sleep(150)
    assert %{state: "new"} = Store.get(s, @k, "m1", "request")
    # the old path delivers it (the session claims the id)
    Agent.update(sess, &claim(&1, "m1"))
    assert %{reason: "delivered (old path)"} = await_request_state(s, @k, "m1", "done")
    assert hands(sess) == []
    assert D1Monitors.violations(s) == []
  end

  test "recordable: messages yes, model settings and other ops no" do
    assert Message.recordable?(%{"op" => "rpc", "rpc" => %{"type" => "prompt", "message" => "x"}})
    assert Message.recordable?(%{"op" => "send", "args" => %{"message" => "x"}})
    refute Message.recordable?(%{"op" => "rpc", "rpc" => %{"type" => "set_model", "model" => "m"}})
    refute Message.recordable?(%{"op" => "presence"})
  end

  defp await_reason(s, id, text, n \\ 200) do
    r = Store.get(s, @k, id, "request")

    cond do
      r && r.reason =~ text -> r
      n == 0 -> flunk("#{id}: reason never matched #{text}: #{inspect(r)}")
      true -> Process.sleep(20) && await_reason(s, id, text, n - 1)
    end
  end
end

defmodule Polianka.Records.MessageRollbackTest do
  @moduledoc "The global rollback flag (c13 rule 4). Not async: the flag is app env, the runner's pass process does not inherit test overrides."
  use ExUnit.Case, async: false
  alias Polianka.Test.D1Monitors

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit
  import Polianka.Records.MessageTest.Fake

  alias Polianka.Records.{Store, Switch}

  @k "message"

  setup do
    s = start_store(:event_store)
    sess = session()
    on_exit(fn -> Process.alive?(sess) && Agent.stop(sess) end)
    %{store: s, sess: sess}
  end

  test "flip shadow -> new -> rollback: rollback stops the runner taking new messages", %{store: s, sess: sess} do
    mode(s, "shadow")
    runner(s, sess)
    mode(s, "new")
    put_msg(s, "m1")
    await_request_state(s, @k, "m1", "done")
    Polianka.Config.put_runtime(:records_rollback, true)
    on_exit(fn -> Polianka.Config.put_runtime(:records_rollback, false) end)
    assert Switch.old?(s, @k, "t1")
    put_msg(s, "m2")
    Process.sleep(200)
    assert %{state: "new"} = Store.get(s, @k, "m2", "request")
    assert turns(sess, "m2") == 0
    assert D1Monitors.violations(s) == []
  end
end
