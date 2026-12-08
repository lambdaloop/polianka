defmodule Polianka.Records.Kit.D2KitTest do
  # The shared reconciler property on `wake` (card wakes) and `ask_answer` requests, with fake topic effects.
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.D2
  alias Polianka.Records.D2.{AskAnswerReconciler, WakeReconciler}
  alias Polianka.Records.{Store, Switch}

  defp log do
    {:ok, a} = Agent.start(fn -> %{attempts: [], escalations: %{}, retries: [], cmd: %{}} end)
    a
  end

  # never taken: every card wake tries 4 times, then fails with one escalation (the queue keeps one per key)
  defp wake_adapter do
    %{
      reconciler: WakeReconciler,
      kinds: ["wake"],
      owner: Switch.owner("t1"),
      writer: Switch.owner("t1"),
      setup: &wake_state/1,
      write: fn ctx, _slot, n ->
        {:ok, _} = D2.request_card_wake(ctx.store, "t1", %{"id" => "a#{n}"}, 0)
        {"wake", "card:a#{n}"}
      end,
      check: fn ctx ->
        %{escalations: esc} = Agent.get(ctx.state.log, & &1)

        for {"wake", "card:" <> aid = id} <- ctx.keys,
            r = Store.get(ctx.store, "wake", id, "request"),
            r.state == "failed" do
          assert Map.has_key?(esc, "card_wake:card" <> aid), "#{id} failed without an escalation"
          assert r.data["attempts"] == 4, "#{id} failed after #{r.data["attempts"]} attempts"
        end
      end,
      effects: fn ctx -> Agent.get(ctx.state.log, &{Enum.sort(&1.attempts), Map.keys(&1.escalations)}) end
    }
  end

  defp wake_state(store) do
    l = log()

    %{
      store: store,
      log: l,
      window_ms: 10,
      receipt: fn _t, _cid, _after -> false end,
      open: fn _t, _aid -> true end,
      head: fn _t -> 0 end,
      attempt: fn _t, aid -> Agent.update(l, &%{&1 | attempts: [aid | &1.attempts]}) && {:ok, "msg:card" <> aid} end,
      record: fn _t, _type, _payload -> :ok end,
      escalate: fn _t, item -> Agent.update(l, &put_in(&1.escalations[item["key"]], item)) end
    }
  end

  # every answer's command is dead until it is sent again once; the retry makes it ok
  defp answer_adapter do
    %{
      reconciler: AskAnswerReconciler,
      kinds: ["ask_answer"],
      owner: Switch.owner("t1"),
      setup: fn store ->
        l = log()

        %{
          store: store,
          log: l,
          command: fn _t, id -> {:ok, %{"status" => Agent.get(l, &Map.get(&1.cmd, id, "dead"))}} end,
          retry: fn _t, id ->
            Agent.update(l, &%{&1 | retries: [id | &1.retries], cmd: Map.put(&1.cmd, id, "ok")})
            {:ok, %{}}
          end
        }
      end,
      write: fn ctx, _slot, n ->
        {:ok, _} =
          D2.record_answer(ctx.store, "t1", "a#{n}", %{"option" => "yes", "actor" => "human"}, %{"id" => "c#{n}"})

        {"ask_answer", "a#{n}"}
      end,
      check: fn ctx ->
        retries = Agent.get(ctx.state.log, & &1.retries)

        for {"ask_answer", aid} <- ctx.keys,
            r = Store.get(ctx.store, "ask_answer", aid, "request"),
            r.state == "done" do
          assert ("c" <> String.trim_leading(aid, "a")) in retries, "#{aid} done but its command was never sent again"
        end
      end,
      effects: fn ctx -> Agent.get(ctx.state.log, &Enum.sort(&1.retries)) end
    }
  end

  property "card wakes pass the reconciler kit" do
    check_reconciler(wake_adapter())
  end

  property "ask answers pass the reconciler kit" do
    check_reconciler(answer_adapter())
  end
end
