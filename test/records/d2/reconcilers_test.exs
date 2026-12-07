defmodule Polianka.Records.D2.ReconcilersTest do
  # Lane D2 kit tests: card wakes and answers as records (props ManagerSeesOutcome, CardResolves; issue #7)
  use ExUnit.Case, async: true

  import Polianka.Records.ReconcilerKit, only: [start_store: 1, start_runner: 2, await_request_state: 5]

  alias Polianka.Records.{D2, Store, Switch}
  alias Polianka.Records.D2.{AskAnswerReconciler, WakeFeed, WakeReconciler}

  @topic "t1"
  @node "node:t1"

  setup do
    store = start_store(:event_store)
    {:ok, log} = Agent.start(fn -> %{calls: [], cmd: %{}, receipt: false, open: true} end)
    on_exit(fn -> if Process.alive?(log), do: Agent.stop(log) end)
    %{store: store, log: log}
  end

  defp fx(store, log, extra) do
    note = fn call -> Agent.update(log, &%{&1 | calls: &1.calls ++ [call]}) end

    %{store: store, window_ms: 10}
    |> Map.merge(card_fx(log, note))
    |> Map.merge(command_fx(log, note))
    |> Map.merge(extra)
  end

  defp card_fx(log, note) do
    %{
      receipt: fn _t, _cid, _after -> Agent.get(log, & &1.receipt) end,
      open: fn _t, _aid -> Agent.get(log, & &1.open) end,
      attempt: fn _t, aid -> note.({:attempt, aid}) && {:ok, "msg:card" <> aid} end,
      record: fn _t, type, payload -> note.({:record, type, payload}) end,
      escalate: fn _t, item -> note.({:escalate, item["key"]}) end,
      head: fn _t -> Agent.get(log, &Map.get(&1, :head, 0)) end,
      start_old: fn t, aid -> note.({:start_old, t, aid}) end,
      old_outcome: fn _t, _aid -> Agent.get(log, &Map.get(&1, :old, :running)) end
    }
  end

  defp command_fx(log, note) do
    %{
      command: fn _t, id -> Agent.get(log, &Map.fetch(&1.cmd, id)) |> found() end,
      retry: fn _t, id ->
        note.({:retry, id})
        Agent.update(log, &put_in(&1.cmd[id], %{"status" => "sent"}))
        {:ok, %{}}
      end
    }
  end

  defp found({:ok, c}), do: {:ok, c}
  defp found(:error), do: {:error, :not_found}

  defp calls(log, tag), do: Agent.get(log, & &1.calls) |> Enum.filter(&(elem(&1, 0) == tag))

  defp runner(store, log, mod, kinds, extra \\ %{}),
    do: start_runner(store, reconciler: mod, kinds: kinds, state: fx(store, log, extra), sweep_ms: 20, id: mod)

  defp card(store, aid \\ "a1", born \\ "new"),
    do: D2.request_card_wake(store, @topic, %{"id" => aid}, 0, born: born)

  defp eventually(fun, n \\ 200) do
    cond do
      fun.() -> true
      n == 0 -> flunk("condition not reached")
      true -> Process.sleep(20) && eventually(fun, n - 1)
    end
  end

  describe "card wake" do
    test "old mode: nothing is sent; an open record goes back to the old loop", %{store: store, log: log} do
      {:ok, _} = card(store)
      runner(store, log, WakeReconciler, ["wake"])
      assert %{} = await_request_state(store, "wake", "card:a1", "cancelled", 5_000)
      assert calls(log, :attempt) == []
      assert calls(log, :start_old) == [{:start_old, @topic, "a1"}]
    end

    test "new mode: sent until the session took it, then done", %{store: store, log: log} do
      :ok = set_mode(store, "wake", "new")
      {:ok, _} = card(store)
      runner(store, log, WakeReconciler, ["wake"])
      eventually(fn -> length(calls(log, :attempt)) >= 2 end)
      Agent.update(log, &%{&1 | receipt: true})
      assert r = await_request_state(store, "wake", "card:a1", "done", 5_000)
      assert r.reason == "delivered"
      assert [{:record, "wake.sent", %{"key" => "carda1", "attempt" => 1}} | _] = calls(log, :record)
      assert calls(log, :escalate) == []
    end

    test "new mode: 4 tries without a receipt fail once with one escalation", %{store: store, log: log} do
      :ok = set_mode(store, "wake", "new")
      {:ok, _} = card(store)
      runner(store, log, WakeReconciler, ["wake"])
      assert r = await_request_state(store, "wake", "card:a1", "failed", 5_000)
      assert r.reason == "not taken after 4 tries"
      assert length(calls(log, :attempt)) == 4
      assert calls(log, :escalate) == [{:escalate, "card_wake:carda1"}]

      assert [{:record, "wake.failed", %{"attempts" => 4}}] =
               Enum.filter(calls(log, :record), &(elem(&1, 1) == "wake.failed"))
    end

    test "issue #7: a runner restart resumes the same wake (attempts kept, nothing lost)", %{store: store, log: log} do
      :ok = set_mode(store, "wake", "new")
      {:ok, _} = card(store)
      %{runner: pid} = runner(store, log, WakeReconciler, ["wake"], %{window_ms: 200})
      eventually(fn -> calls(log, :attempt) != [] end)
      :ok = stop_supervised(WakeReconciler)
      refute Process.alive?(pid)
      n = Store.get(store, "wake", "card:a1", "request").data["attempts"]
      assert n >= 1

      runner(store, log, WakeReconciler, ["wake"], %{window_ms: 10})
      assert r = await_request_state(store, "wake", "card:a1", "failed", 5_000)
      assert r.data["attempts"] == 4
      assert length(calls(log, :attempt)) == 4
    end

    test "an answered card ends the wake without more tries", %{store: store, log: log} do
      :ok = set_mode(store, "wake", "new")
      Agent.update(log, &%{&1 | open: false})
      {:ok, _} = card(store)
      runner(store, log, WakeReconciler, ["wake"])
      assert %{reason: "ask closed"} = await_request_state(store, "wake", "card:a1", "done", 5_000)
      assert calls(log, :attempt) == []
    end

    test "shadow mode: the record follows without sending, recording or escalating", %{store: store, log: log} do
      :ok = set_mode(store, "wake", "shadow")
      {:ok, _} = card(store, "a1", "shadow")
      runner(store, log, WakeReconciler, ["wake"])
      assert %{} = await_request_state(store, "wake", "card:a1", "failed", 5_000)
      assert Agent.get(log, & &1.calls) == []
    end

    test "a repeat request for the same card is a no-op", %{store: store} do
      {:ok, _} = card(store)
      assert {:ok, _} = card(store)
      assert [_] = Store.list(store, kinds: ["wake"])
    end
  end

  describe "manager wake feed" do
    test "the manager reads open wakes by cursor; a crash before ack loses nothing", %{store: store, log: log} do
      :ok = set_mode(store, "wake", "new")
      {:ok, _} = D2.request_answer_wake(store, @topic, "a1", %{"option" => "yes"})
      {:ok, _} = card(store, "a2")
      {[w], next} = WakeFeed.read(store)
      assert w.id == "answer:a1"
      # reader crashed before ack: the same wake comes again
      assert {[%{id: "answer:a1"}], ^next} = WakeFeed.read(store)
      :ok = WakeFeed.ack(store, next)
      assert {[], _} = WakeFeed.read(store)

      runner(store, log, WakeReconciler, ["wake"], %{receipt: fn _, _, _ -> true end})
      assert %{reason: "taken by manager"} = await_request_state(store, "wake", "answer:a1", "done", 5_000)
    end
  end

  describe "ask answer" do
    defp answer(store, aid, cmd_id, actor \\ "human") do
      D2.record_answer(store, @topic, aid, %{"option" => "yes", "actor" => actor}, %{"id" => cmd_id, "actor" => actor})
    end

    test "old mode writes no record", %{store: store} do
      assert answer(store, "a1", "c1") == :old
      assert Store.list(store, kinds: ["ask_answer"]) == []
    end

    test "writer follows the answering actor (spec G2)" do
      assert D2.answer_writer(%{"actor" => "human"}) == "lili"
      assert D2.answer_writer(%{"actor" => "manager", "session" => "s1"}) == "manager:s1"
      assert D2.answer_writer(%{"actor" => "hub"}) == "hub"
    end

    test "new mode: delivered command -> done (no manager wake written yet)", %{store: store, log: log} do
      :ok = set_mode(store, "ask_answer", "new")
      Agent.update(log, &put_in(&1.cmd["c1"], %{"status" => "sent"}))
      {:ok, _} = answer(store, "a1", "c1")
      runner(store, log, AskAnswerReconciler, ["ask_answer"])
      assert %{} = await_request_state(store, "ask_answer", "a1", "running", 5_000)
      Agent.update(log, &put_in(&1.cmd["c1"], %{"status" => "ok"}))
      assert r = await_request_state(store, "ask_answer", "a1", "done", 5_000)
      assert r.writer == "lili" and r.owner == @node and r.data["effect_key"] == "ask_answer:a1"
      assert Store.get(store, "wake", "answer:a1", "request") == nil
    end

    test "new mode: a dead delivery is sent again under the same id", %{store: store, log: log} do
      :ok = set_mode(store, "ask_answer", "new")
      Agent.update(log, &put_in(&1.cmd["c1"], %{"status" => "dead"}))
      {:ok, _} = answer(store, "a1", "c1")
      runner(store, log, AskAnswerReconciler, ["ask_answer"])
      eventually(fn -> calls(log, :retry) == [{:retry, "c1"}] end)
      Agent.update(log, &put_in(&1.cmd["c1"], %{"status" => "ok"}))
      assert %{data: %{"retries" => 1}} = await_request_state(store, "ask_answer", "a1", "done", 5_000)
    end

    test "new mode: still dead after 3 retries -> failed", %{store: store, log: log} do
      :ok = set_mode(store, "ask_answer", "new")
      Agent.update(log, &put_in(&1.cmd["c1"], %{"status" => "dead"}))
      dead = fn _t, id -> Agent.update(log, &%{&1 | calls: &1.calls ++ [{:retry, id}]}) && {:ok, %{}} end
      {:ok, _} = answer(store, "a1", "c1")
      runner(store, log, AskAnswerReconciler, ["ask_answer"], %{retry: dead})
      assert r = await_request_state(store, "ask_answer", "a1", "failed", 5_000)
      assert r.reason == "command dead after 3 retries"
      assert length(calls(log, :retry)) == 3
    end

    test "shadow mode mirrors the command and never retries", %{store: store, log: log} do
      :ok = set_mode(store, "ask_answer", "shadow")
      Agent.update(log, &put_in(&1.cmd["c1"], %{"status" => "failed"}))
      {:ok, _} = answer(store, "a1", "c1")
      runner(store, log, AskAnswerReconciler, ["ask_answer"])

      assert %{reason: "shadow mirror: command failed"} =
               await_request_state(store, "ask_answer", "a1", "failed", 5_000)

      assert calls(log, :retry) == []
      assert Store.get(store, "wake", "answer:a1", "request") == nil
    end
  end

  describe "switch" do
    test "rollback through the real switch: the runner hands new-born wakes back to the old loop",
         %{store: store, log: log} do
      :ok = set_mode(store, "wake", "new")
      {:ok, _} = card(store, "a1", "new")
      {:ok, _} = card(store, "a2", "handover")
      {:ok, _} = card(store, "a3", "shadow")
      # far-off next try: the records stay open while the switch is new
      for id <- ~w(card:a1 card:a2 card:a3),
          do:
            Store.advance(store, @node, "wake", id, "running", %{
              reason: "waiting",
              data: %{"next_ms" => D2.now_ms() + 3_600_000}
            })

      runner(store, log, WakeReconciler, ["wake"])
      Process.sleep(100)
      assert calls(log, :start_old) == []

      :ok = set_mode(store, "wake", "old")
      r1 = await_request_state(store, "wake", "card:a1", "cancelled", 5_000)
      assert r1.reason == "rollback: handed back to the old loop"
      assert %{} = await_request_state(store, "wake", "card:a2", "cancelled", 5_000)
      r3 = await_request_state(store, "wake", "card:a3", "cancelled", 5_000)
      assert r3.reason == "rollback: the old loop runs this wake"
      assert Enum.sort(calls(log, :start_old)) == [{:start_old, @topic, "a1"}, {:start_old, @topic, "a2"}]
    end

    test "flip backfill: a running old loop hands its wake to a record and stops", %{store: store, log: log} do
      ask = %{"id" => "a1"}
      me = self()

      loop = fn ->
        Polianka.Topic.CardWake.run(nil, @topic, ask, "now",
          attempt: fn n ->
            send(me, {:old_attempt, n})
            {:ok, "msg:carda1"}
          end,
          sleep: fn _ -> :ok end,
          head: fn -> 7 end,
          receipt: fn _, _ -> false end,
          open: fn -> true end,
          record: fn _, _ -> :ok end,
          escalate: fn _ -> :ok end,
          handover: fn n, after_seq -> D2.handover(@topic, ask, n, after_seq, store) end
        )
      end

      # old mode: the loop keeps all its tries
      assert loop.() == :failed
      for n <- 1..4, do: assert_received({:old_attempt, ^n})

      :ok = set_mode(store, "wake", "new")
      assert loop.() == :handed_over
      assert_received {:old_attempt, 1}
      refute_received {:old_attempt, 2}
      r = Store.get(store, "wake", "card:a1", "request")
      assert %{state: "new", data: %{"attempts" => 1, "head" => 7, "born" => "handover"}} = r

      # the record goes on from try 2
      runner(store, log, WakeReconciler, ["wake"])
      eventually(fn -> calls(log, :attempt) != [] end)
      assert %{"attempts" => 2} = Store.get(store, "wake", "card:a1", "request").data

      # a record that ended (handed back) is not reused: the loop keeps going
      Store.advance(store, @node, "wake", "card:a1", "cancelled", %{reason: "rollback: handed back to the old loop"})
      refute D2.handover(@topic, ask, 1, 7, store)
    end

    test "each try re-anchors the receipt check on the head read just before it", %{store: store, log: log} do
      :ok = set_mode(store, "wake", "new")
      {:ok, _} = card(store)
      Agent.update(log, &Map.put(&1, :head, 42))
      me = self()

      receipt = fn _, _, after_seq ->
        send(me, {:after, after_seq})
        false
      end

      runner(store, log, WakeReconciler, ["wake"], %{receipt: receipt})
      assert_receive {:after, 0}, 5_000
      eventually(fn -> Store.get(store, "wake", "card:a1", "request").data["head"] == 42 end)
      assert_receive {:after, 42}, 5_000
    end

    test "card_wake picks the path by mode; new falls back to the old loop when the record write fails",
         %{store: store} do
      me = self()
      old = fn -> send(me, :old_loop) end
      D2.card_wake(store, @topic, %{"id" => "a1"}, old)
      assert_received :old_loop
      assert Store.list(store, kinds: ["wake"]) == []

      :ok = set_mode(store, "wake", "new")
      D2.card_wake(store, @topic, %{"id" => "a2"}, old)
      refute_received :old_loop
      assert %{state: "new"} = Store.get(store, "wake", "card:a2", "request")
    end

    test "shadow calls the old loop unchanged and writes a shadow-born record", %{store: store} do
      :ok = set_mode(store, "wake", "shadow")
      me = self()
      D2.card_wake(store, @topic, %{"id" => "a1"}, fn -> send(me, :old_loop) end)
      assert_received :old_loop
      assert %{data: %{"born" => "shadow"}, parent: "ask_answer:a1"} = Store.get(store, "wake", "card:a1", "request")
    end

    test "shadow compare: the ended record is compared with the old loop's events", %{log: log} do
      for {old, topic} <- [{:ended, "t-same"}, {:failed, "t-differ"}] do
        topic = topic <> "-#{System.unique_integer([:positive])}"
        store = start_store(:event_store)
        {:ok, _} = Switch.set(store, "lili", "wake", topic, "shadow")
        {:ok, _} = D2.request_card_wake(store, topic, %{"id" => "a1"}, 0, born: "shadow")
        Agent.update(log, &Map.merge(&1, %{old: old, receipt: true}))

        start_runner(store,
          reconciler: WakeReconciler,
          kinds: ["wake"],
          owner: "node:" <> topic,
          state: fx(store, log, %{}),
          sweep_ms: 20,
          id: {:shadow, topic}
        )

        assert %{reason: "delivered"} = await_request_state(store, "wake", "card:a1", "done", 5_000)
        report = Polianka.Records.Shadow.report("wake", topic)
        if old == :ended, do: assert(report.same == 1), else: assert(report.differ == 1)
      end
    end
  end

  defp set_mode(store, kind, mode) do
    case Switch.set(store, "lili", kind, @topic, mode) do
      {:ok, _} -> :ok
      :ok -> :ok
      other -> other
    end
  end
end
