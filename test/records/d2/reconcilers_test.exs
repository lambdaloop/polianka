defmodule Polianka.Records.D2.ReconcilersTest do
  # Lane D2 kit tests: card wakes and answers as records (props ManagerSeesOutcome, CardResolves; issue #7)
  use ExUnit.Case, async: true

  import Polianka.Records.ReconcilerKit, only: [start_store: 1, start_runner: 2, await_request_state: 5]

  alias Polianka.Records.{D2, Store}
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
      head: fn _t -> Agent.get(log, &Map.get(&1, :head, 0)) end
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

  defp card(store, aid \\ "a1"), do: D2.request_card_wake(store, @topic, %{"id" => aid}, 0)

  defp eventually(fun), do: :ok = Polianka.TestWait.until(fun)

  defp stored_attempts(store), do: Store.get(store, "wake", "card:a1", "request").data["attempts"] || 0

  describe "card wake" do
    test "new mode: sent until the session took it, then done", %{store: store, log: log} do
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
      {:ok, _} = card(store)
      %{runner: pid} = runner(store, log, WakeReconciler, ["wake"], %{window_ms: 200})
      eventually(fn -> stored_attempts(store) >= 1 end)
      :ok = stop_supervised(WakeReconciler)
      refute Process.alive?(pid)
      assert stored_attempts(store) >= 1

      runner(store, log, WakeReconciler, ["wake"], %{window_ms: 10})
      assert r = await_request_state(store, "wake", "card:a1", "failed", 5_000)
      assert r.data["attempts"] == 4
      assert length(calls(log, :attempt)) == 4
    end

    test "an answered card ends the wake without more tries", %{store: store, log: log} do
      Agent.update(log, &%{&1 | open: false})
      {:ok, _} = card(store)
      runner(store, log, WakeReconciler, ["wake"])
      assert %{reason: "ask closed"} = await_request_state(store, "wake", "card:a1", "done", 5_000)
      assert calls(log, :attempt) == []
    end

    test "a repeat request for the same card is a no-op", %{store: store} do
      {:ok, _} = card(store)
      assert {:ok, _} = card(store)
      assert [_] = Store.list(store, kinds: ["wake"])
    end
  end

  describe "manager wake feed" do
    test "the manager reads open wakes by cursor; a crash before ack loses nothing", %{store: store, log: log} do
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

    test "writer follows the answering actor (spec G2)" do
      assert D2.answer_writer(%{"actor" => "human"}) == "lili"
      assert D2.answer_writer(%{"actor" => "manager", "session" => "s1"}) == "manager:s1"
      assert D2.answer_writer(%{"actor" => "hub"}) == "hub"
    end

    test "new mode: delivered command -> done (no manager wake written yet)", %{store: store, log: log} do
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
      Agent.update(log, &put_in(&1.cmd["c1"], %{"status" => "dead"}))
      {:ok, _} = answer(store, "a1", "c1")
      runner(store, log, AskAnswerReconciler, ["ask_answer"])
      eventually(fn -> calls(log, :retry) == [{:retry, "c1"}] end)
      Agent.update(log, &put_in(&1.cmd["c1"], %{"status" => "ok"}))
      assert %{data: %{"retries" => 1}} = await_request_state(store, "ask_answer", "a1", "done", 5_000)
    end

    test "new mode: still dead after 3 retries -> failed", %{store: store, log: log} do
      Agent.update(log, &put_in(&1.cmd["c1"], %{"status" => "dead"}))
      dead = fn _t, id -> Agent.update(log, &%{&1 | calls: &1.calls ++ [{:retry, id}]}) && {:ok, %{}} end
      {:ok, _} = answer(store, "a1", "c1")
      runner(store, log, AskAnswerReconciler, ["ask_answer"], %{retry: dead})
      assert r = await_request_state(store, "ask_answer", "a1", "failed", 5_000)
      assert r.reason == "command dead after 3 retries"
      assert length(calls(log, :retry)) == 3
    end
  end

  describe "fallback loop" do
    test "a running fallback loop hands its wake to a record and stops", %{store: store, log: log} do
      ask = %{"id" => "a1"}
      me = self()

      loop = fn ->
        Polianka.Topic.CardWake.run(nil, @topic, ask, "now",
          attempt: fn n ->
            send(me, {:loop_attempt, n})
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

      assert loop.() == :handed_over
      assert_received {:loop_attempt, 1}
      refute_received {:loop_attempt, 2}
      r = Store.get(store, "wake", "card:a1", "request")
      assert %{state: "new", data: %{"attempts" => 1, "head" => 7, "born" => "handover"}} = r

      # the record goes on from try 2
      runner(store, log, WakeReconciler, ["wake"])
      # the reconciler sends try 2 and then records it: wait for the record, not only the send
      eventually(fn -> calls(log, :attempt) != [] end)
      eventually(fn -> Store.get(store, "wake", "card:a1", "request").data["attempts"] == 2 end)

      # a record that ended is not reused: the loop keeps going
      Store.advance(store, @node, "wake", "card:a1", "cancelled", %{reason: "test"})
      refute D2.handover(@topic, ask, 1, 7, store)
    end

    test "each try re-anchors the receipt check on the head read just before it", %{store: store, log: log} do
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

    test "card_wake writes the record and does not start the fallback loop", %{store: store} do
      me = self()
      old = fn -> send(me, :fallback_loop) end
      D2.card_wake(store, @topic, %{"id" => "a2"}, old)
      refute_received :fallback_loop
      assert %{state: "new"} = Store.get(store, "wake", "card:a2", "request")
    end
  end
end
