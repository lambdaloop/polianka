defmodule Polianka.Records.MessageTest.Fake do
  @moduledoc false
  # The fake session: plays `Polianka.Session.Server.Sends` (a claim per cmd id) and the edge's unattached memory.
  import Polianka.Records.ReconcilerKit, only: [start_runner: 2]

  alias Polianka.Records.Message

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
end

defmodule Polianka.Records.MessageTest do
  @moduledoc """
  Lane D1 `message` kind on the shared reconciler kit: a fake session plays `Polianka.Session.Server.Sends`
  (a claim per cmd id, so the model gets an id at most once) and the edge's unattached memory (`st.refused`).
  Properties checked: NeverRefused, DraftOnlyOnAccept, NotSentMeansNotSent, StatusTruthful, AtMostOnceToModel,
  SendsDelivered, PageSaysDelivered, order per session, REQ_FIRST across a runner restart, a record of the retired shadow mode.
  """
  use ExUnit.Case, async: true
  alias Polianka.Test.D1Monitors

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Message, Store}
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
    r = put_msg(s, "m1")
    assert Message.status(r) == "queued"
    runner(s, sess)
    done = await_request_state(s, @k, "m1", "done")
    assert done.reason == "delivered"
    assert Message.status(done) == "delivered"
    assert turns(sess, "m1") == 1 and tries(sess, "m1") == 1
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
    put_msg(s, "m1", %{}, deadline_ms: System.os_time(:millisecond) - 1)
    runner(s, sess)
    r = await_request_state(s, @k, "m1", "failed")
    assert r.reason =~ "expired"
    assert turns(sess, "m1") == 0 and hands(sess) == []
    assert D1Monitors.violations(s) == []
  end

  test "a hand the session refuses is failed with the reason (NotSentMeansNotSent)", %{store: s, sess: sess} do
    Agent.update(sess, &%{&1 | refuse: MapSet.new(["m1"])})
    put_msg(s, "m1")
    runner(s, sess)
    r = await_request_state(s, @k, "m1", "failed")
    assert r.reason =~ "not delivered: unknown session"
    assert turns(sess, "m1") == 0
    assert D1Monitors.violations(s) == []
  end

  test "a hand that cannot reach the session is retried, never failed, then delivered once", %{store: s, sess: sess} do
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

  test "running is written before the hand: a restart re-hands, the model gets it once", %{store: s, sess: sess} do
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

  test "a record of the retired shadow mode is handed and delivered once", %{store: s, sess: sess} do
    put_msg(s, "m1", %{"shadow" => true})
    runner(s, sess)
    assert %{state: "done"} = await_request_state(s, @k, "m1", "done")
    assert turns(sess, "m1") == 1
    assert D1Monitors.violations(s) == []
  end

  test "recordable: messages yes, model settings and other ops no" do
    assert Message.recordable?(%{"op" => "rpc", "rpc" => %{"type" => "prompt", "message" => "x"}})
    assert Message.recordable?(%{"op" => "send", "args" => %{"message" => "x"}})
    refute Message.recordable?(%{"op" => "rpc", "rpc" => %{"type" => "set_model", "model" => "m"}})
    # a model list read is answered to the hub; a message record is handed on and its answer dropped
    refute Message.recordable?(%{"op" => "rpc", "rpc" => %{"type" => "get_available_models"}})
    refute Message.recordable?(%{"op" => "rpc", "rpc" => %{"type" => "get_available_models", "refresh" => true}})
    refute Message.recordable?(%{"op" => "presence"})
  end

  # live t_01M7XDFDD2KVA2AVE6Y65G7JGF 2026-12-08: a message taken by a session still connecting after a node restart
  # gets the edge's `sent` mark, then jcode's `injected` once it attaches: one turn, but model_got read 2
  test "a hand-off mark plus jcode's injected is one model delivery (AtMostOnceToModel)", %{store: s, sess: sess} do
    ev = fn how, cid -> %{"type" => "input.delivered", "payload" => %{"cmd_id" => cid, "how" => how, "node" => "a"}} end
    evs = [ev.("sent", "m1"), ev.("injected", "m1"), ev.("queued", "other")]
    put_msg(s, "m1")
    runner(s, sess, delivered?: fn r -> Message.model_count(evs, r.id) end)
    done = await_request_state(s, @k, "m1", "done")
    assert done.data["model_got"] == 1
    assert D1Monitors.violations(s) == []
  end

  test "model_count: injected events count, a hand-off mark alone is one, nothing is zero" do
    ev = fn how, cid -> %{"payload" => %{"cmd_id" => cid, "how" => how}} end
    assert Message.model_count([], "m") == 0
    assert Message.model_count([ev.("queued", "m")], "m") == 1
    assert Message.model_count([ev.("sent", "m"), ev.("injected", "m")], "m") == 1
    assert Message.model_count([ev.("injected", "m"), ev.("queued", "m")], "m") == 1
    assert Message.model_count([ev.("injected", "m"), ev.("injected", "m~2")], "m") == 2
    assert Message.model_count([ev.("injected", "x")], "m") == 0
  end

  # live t_01M7XDFDD2KVA2AVE6Y65G7JGF 2026-12-08: an abort writes no delivery event, so it stayed running and was
  # re-handed every 30 s, stopping each new turn of the session (13 turns in a day)
  test "an abort is handed once and done, never re-handed to stop a later turn", %{store: s, sess: sess} do
    put_msg(s, "ab", %{"op" => "abort"})
    runner(s, sess, delivered?: fn _ -> false end)
    done = await_request_state(s, @k, "ab", "done")
    assert done.reason == "applied" and done.data["applied"] == true
    Process.sleep(500)
    assert hands(sess) == ["ab"]
    assert D1Monitors.violations(s) == []
  end

  test "an abort left running by an older node is settled without a hand", %{store: s, sess: sess} do
    put_msg(s, "ab", %{"op" => "abort"})
    {:ok, _} = Store.advance(s, "node:t1", @k, "ab", "accepted")
    {:ok, _} = Store.advance(s, "node:t1", @k, "ab", "running", %{reason: "handed", data: %{"handed_ms" => 1}})
    runner(s, sess, delivered?: fn _ -> false end)
    assert %{reason: "applied earlier"} = await_request_state(s, @k, "ab", "done")
    assert hands(sess) == []
    assert D1Monitors.violations(s) == []
  end

  # live t_01M71BV688Q0P3EZFPNF74AREY 2026-12-17: a reopen_session record (data op "prompt") never got an
  # input.delivered event under its own id, so it was re-handed every 30 s and re-sent the text as a new turn
  test "a reopen record is a control op: handed once, never re-handed", %{store: s, sess: sess} do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    hand = fn _r -> Agent.update(counter, &(&1 + 1)) && {:ok, %{"accepted" => true}} end
    cmd = %{"op" => "reopen_session", "args" => %{"node" => "n1", "text" => "where is it"}, "session" => "a"}
    put_msg(s, "re1", %{"cmd" => cmd, "op" => "prompt", "sid" => "a"})
    runner(s, sess, hand: hand, delivered?: fn _ -> false end)
    assert %{reason: "applied"} = await_request_state(s, @k, "re1", "done")
    Process.sleep(700)
    assert Agent.get(counter, & &1) == 1
    assert D1Monitors.violations(s) == []
  end

  test "a prompt handed max_hands times with no delivery event is failed, not handed on", %{store: s, sess: sess} do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    hand = fn _r -> Agent.update(counter, &(&1 + 1)) && {:ok, %{"accepted" => true}} end
    put_msg(s, "lp1")
    runner(s, sess, hand: hand, delivered?: fn _ -> false end, max_hands: 3)
    r = await_request_state(s, @k, "lp1", "failed")
    assert r.reason =~ "handed 3 times"
    assert Agent.get(counter, & &1) == 3
  end

  test "a queued hand does not count towards max_hands", %{store: s, sess: sess} do
    {:ok, counter} = Agent.start_link(fn -> 0 end)
    hand = fn _r -> Agent.update(counter, &(&1 + 1)) && {:ok, %{"queued" => true, "reason" => "topic_not_running"}} end
    put_msg(s, "lq1")
    runner(s, sess, hand: hand, delivered?: fn _ -> false end, max_hands: 2)
    assert eventually(fn -> Agent.get(counter, & &1) >= 4 end)
    assert %{state: "running"} = Store.get(s, @k, "lq1", "request")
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
