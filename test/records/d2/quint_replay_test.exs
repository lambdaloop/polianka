defmodule Polianka.Records.D2.QuintReplayTest do
  # Lane D2 replay of recs.qnt (dev/sessions/records-build/quint/recs.qnt) steps against the real store and
  # reconcilers. Model vocabulary: `wake(x, id)` appends a wake record once per id (line 121), `applyN` "ans"
  # wakes the manager (line 199), "reqdone" wakes (line 202), `mgrRead` takes every wake by cursor (line 335),
  # `readerCrash` loses nothing (line 339). Props: ManagerSeesOutcome (line 722), CardResolves (line 723).
  use ExUnit.Case, async: true

  import Polianka.Records.ReconcilerKit, only: [start_store: 1]

  alias Polianka.Records.{D2, Store, Switch}
  alias Polianka.Records.D2.{AskAnswerReconciler, WakeFeed, WakeReconciler}
  alias Polianka.Test.QuintReplay, as: R

  @topic "t1"
  @node "node:t1"

  setup do
    store = start_store(:event_store)
    for kind <- ["wake", "ask_answer"], do: Switch.set(store, "lili", kind, @topic, "new")
    {:ok, cmd} = Agent.start(fn -> "sent" end)
    on_exit(fn -> if Process.alive?(cmd), do: Agent.stop(cmd) end)
    %{store: store, cmd: cmd}
  end

  # ---- ManagerSeesOutcome: wakes are records the manager takes by cursor ----

  @wakes %{
    actions: %{
      "ans" => &__MODULE__.ans/1,
      "reqdone" => &__MODULE__.reqdone/1,
      "mgrRead" => &__MODULE__.mgr_read/1,
      "readerCrash" => &__MODULE__.reader_crash/1,
      "drain" => &__MODULE__.drain/1
    },
    project: &__MODULE__.project_wakes/1,
    observe: &__MODULE__.observe_wakes/1
  }

  def ans(%{ctx: %{store: s}}), do: ops(ok(D2.request_answer_wake(s, @topic, "1", %{})))
  def reqdone(%{picks: %{"r" => r}, ctx: %{store: s}}), do: ops(ok(request_wake(s, "req:#{r}")))

  def mgr_read(%{ctx: %{store: s}}) do
    {_wakes, next} = WakeFeed.read(s)
    WakeFeed.ack(s, next)
    []
  end

  def reader_crash(%{ctx: %{store: s}}) do
    {_wakes, _next} = WakeFeed.read(s)
    []
  end

  def drain(%{ctx: %{store: s}}) do
    for r <- wake_recs(s), r.state in ["new", "accepted", "running"] do
      case WakeReconciler.reconcile(r, :read_in_reconcile, %{store: s}) do
        {:advance, state, reason} -> ok(Store.advance(s, @node, "wake", r.id, state, %{reason: reason}))
        :unchanged -> :ok
      end
    end

    []
  end

  def project_wakes(s), do: %{wakes: Enum.sort(s["wakes"]), known: Enum.sort(s["mgrKnows"])}

  def observe_wakes(%{store: s}) do
    recs = wake_recs(s)
    known = for r <- recs, r.state == "done" or WakeFeed.taken?(s, r), do: r.id
    %{wakes: Enum.sort(Enum.map(recs, & &1.id)), known: Enum.sort(known)}
  end

  defp w(action, wakes, known, picks \\ %{}),
    do: %{"mbt::actionTaken" => action, "mbt::nondetPicks" => picks, "wakes" => wakes, "mgrKnows" => known}

  test "issue #7: a reader crash loses no wake, a repeated wake is one record, the manager sees every outcome",
       ctx do
    trace = [
      w("init", [], []),
      w("ans", ["answer:1"], []),
      w("ans", ["answer:1"], []),
      w("reqdone", ["answer:1", "req:2"], [], %{"r" => 2}),
      w("readerCrash", ["answer:1", "req:2"], []),
      w("readerCrash", ["answer:1", "req:2"], []),
      w("mgrRead", ["answer:1", "req:2"], ["answer:1", "req:2"]),
      w("drain", ["answer:1", "req:2"], ["answer:1", "req:2"]),
      w("reqdone", ["answer:1", "req:2", "req:3"], ["answer:1", "req:2"], %{"r" => 3}),
      w("drain", ["answer:1", "req:2", "req:3"], ["answer:1", "req:2"]),
      w("mgrRead", ["answer:1", "req:2", "req:3"], ["answer:1", "req:2", "req:3"])
    ]

    assert :ok = R.run(trace, @wakes, ctx)
    assert {[], _} = WakeFeed.read(ctx.store)
    assert D2.checks(ctx.store) == %{"open_past_deadline" => 0, "ended_without_reason" => 0}
  end

  # ---- CardResolves: after ask, eventually ans and adv ----

  @card %{
    actions: %{
      "ask" => &__MODULE__.ask/1,
      "answer" => &__MODULE__.answer/1,
      "fail" => &__MODULE__.fail/1,
      "adv" => &__MODULE__.adv/1
    },
    project: &__MODULE__.project_card/1,
    observe: &__MODULE__.observe_card/1
  }

  def ask(_), do: []

  def answer(%{ctx: %{store: s}}) do
    cmd = %{"id" => "c1", "actor" => "human", "via" => "web"}
    ok(D2.record_answer(s, @topic, "1", %{"option" => "yes", "text" => "yes"}, cmd))
    []
  end

  def fail(step), do: settle(step, "failed")
  def adv(step), do: settle(step, "ok")

  defp settle(%{ctx: %{store: s, cmd: c}}, status) do
    Agent.update(c, fn _ -> status end)

    fx = %{
      store: s,
      command: fn _t, _id -> {:ok, %{"status" => Agent.get(c, & &1)}} end,
      retry: fn _t, _id ->
        Agent.update(c, fn _ -> "sent" end)
        {:ok, %{}}
      end
    }

    r = Store.get(s, "ask_answer", "1", "request")

    case AskAnswerReconciler.reconcile(r, :read_in_reconcile, fx) do
      {:advance, state, reason} ->
        ok(Store.advance(s, @node, "ask_answer", "1", state, %{reason: reason}))

      {:advance, state, reason, data} ->
        ok(Store.advance(s, @node, "ask_answer", "1", state, %{reason: reason, data: data}))

      :unchanged ->
        :ok
    end

    []
  end

  # the model's answer wake (`wake` after `ans`) is not projected: the `"answer:<ask>"` wake is not written until
  # the manager reads WakeFeed with the wake budget (review item 5); the wakes trace above covers the record side
  def project_card(s), do: %{ans: s["ans"], adv: s["adv"]}

  def observe_card(%{store: s}) do
    a = R.request_state(s, "ask_answer", "1")
    %{ans: a != nil, adv: a == "done"}
  end

  defp c(action, ans, adv, wake), do: %{"mbt::actionTaken" => action, "ans" => ans, "adv" => adv, "wake" => wake}

  test "a card answer is a record, a failed command is retried, the flow advances", ctx do
    trace = [
      c("init", false, false, false),
      c("ask", false, false, false),
      c("answer", true, false, false),
      c("answer", true, false, false),
      c("fail", true, false, false),
      c("adv", true, true, true)
    ]

    assert :ok = R.run(trace, @card, ctx)
    assert Store.get(ctx.store, "ask_answer", "1", "request").data["retries"] == 1
    assert D2.checks(ctx.store) == %{"open_past_deadline" => 0, "ended_without_reason" => 0}
  end

  test "gate 5 monitor: an answer nobody finished past its deadline reads non-zero", ctx do
    answer(%{ctx: ctx})
    r = Store.get(ctx.store, "ask_answer", "1", "request")
    assert D2.checks(ctx.store, r.deadline_ms)["open_past_deadline"] == 0
    assert D2.checks(ctx.store, r.deadline_ms + 61_000)["open_past_deadline"] == 1
  end

  defp request_wake(s, id), do: Store.request(s, @node, "wake", id, %{topic: @topic, owner: @node})
  defp wake_recs(s), do: Store.list(s, kinds: ["wake"], half: "request")

  defp ops(:ok), do: []

  defp ok({:ok, _}), do: :ok
  defp ok(:ok), do: :ok
  defp ok(other), do: flunk("unexpected #{inspect(other)}")
end
