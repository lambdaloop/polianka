defmodule Polianka.Commands.HeldTest do
  use ExUnit.Case, async: false

  alias Polianka.Commands.Queue
  alias Polianka.Watches.Wake

  setup do
    unless Process.whereis(Polianka.Commands.QueueSup),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Commands.QueueSup, strategy: :one_for_one})

    {:ok, live} = Agent.start_link(fn -> false end)
    {:ok, topic: "held-#{System.unique_integer([:positive])}", live: live}
  end

  # a wake command for `owner`; the wake callback answers :pending_resume until `live` is true
  defp wake_item(id, owner, text, live, steer \\ false) do
    me = self()

    wake = fn o, t, d, _ ->
      send(me, {:wake, o, t, d})
      if Agent.get(live, & &1), do: :delivered, else: :pending_resume
    end

    cmd = Wake.command(owner, text, %{"watches" => [id], "kinds" => ["done"]}, steer, id)
    Wake.item(cmd, wake, me, 2_000)
  end

  defp cast(id) do
    receive do
      {:"$gen_cast", {:cmd_result, nil, %{"id" => ^id} = f}} -> f
    after
      3_000 -> flunk("no result for #{id}")
    end
  end

  test "a wake for an away owner is parked, not retried, and does not block other commands of the node", %{
    topic: t,
    live: live
  } do
    Queue.submit(t, wake_item("wake:a", "s1", "A", live))
    assert_receive {:wake, "s1", "A", _}, 1_000
    assert_receive {:"$gen_cast", {:cmd_held, "wake:a"}}, 1_000
    refute_receive {:wake, _, _, _}, 400
    assert [%{id: "wake:a", attempts: 0, held: true}] = Queue.snapshot(t)

    me = self()
    cmd = %{"id" => "rpc1", "op" => "rpc", "node" => "s1", "created_at" => DateTime.to_iso8601(DateTime.utc_now())}
    other = %{id: "rpc1", cmd: cmd, frame: %{"op" => "rpc"}, reply_to: me, send: fn -> {:ok, %{"accepted" => true}} end}
    Queue.submit(t, other)
    assert cast("rpc1")["ok"]
  end

  test "release merges the parked follow-up wakes of an owner into one message, each answered under its own id", %{
    topic: t,
    live: live
  } do
    for {id, text} <- [{"wake:a", "A"}, {"wake:b", "B"}, {"wake:c", "C"}],
        do: Queue.submit(t, wake_item(id, "s1", text, live))

    for _ <- 1..3, do: assert_receive({:"$gen_cast", {:cmd_held, _}}, 1_000)
    flush()
    Agent.update(live, fn _ -> true end)
    Queue.release(t, "s1")
    assert_receive {:wake, "s1", text, %{"watches" => ids}}, 2_000
    assert text == "A\n\nB\n\nC" and ids == ["wake:a", "wake:b", "wake:c"]
    for id <- ["wake:a", "wake:b", "wake:c"], do: assert(cast(id)["ok"])
    refute_receive {:wake, _, _, _}, 300
    Queue.release(t, "s1")
    refute_receive {:wake, _, _, _}, 300
  end

  test "steer wakes merge into one steer and other owners are not released", %{topic: t, live: live} do
    Queue.submit(t, wake_item("wake:s1", "s1", "S1", live, true))
    Queue.submit(t, wake_item("wake:s2", "s1", "S2", live, true))
    Queue.submit(t, wake_item("wake:o", "s2", "O", live))
    for _ <- 1..3, do: assert_receive({:"$gen_cast", {:cmd_held, _}}, 1_000)
    flush()
    Agent.update(live, fn _ -> true end)
    Queue.release(t, "s1")
    assert_receive {:wake, "s1", "S1\n\nS2", %{"watches" => ids}}, 2_000
    assert ids == ["wake:s1", "wake:s2"]
    refute_receive {:wake, "s2", _, _}, 300
  end

  test "an owner that resumed while the attempt was in flight gets the wake again at once", %{topic: t, live: live} do
    me = self()
    cmd = Wake.command("s1", "A", %{"watches" => ["wake:r"], "kinds" => ["done"]}, false, "wake:r")

    slow = fn _, _, _, _ ->
      send(me, {:started, self()})
      receive do: (:go -> if(Agent.get(live, & &1), do: :delivered, else: :pending_resume))
    end

    Queue.submit(t, Wake.item(cmd, slow, me, 5_000))
    assert_receive {:started, pid}, 1_000
    Queue.release(t, "s1")
    Process.sleep(50)
    send(pid, :go)
    assert_receive {:started, pid2}, 2_000
    Agent.update(live, fn _ -> true end)
    send(pid2, :go)
    assert cast("wake:r")["ok"]
  end

  test "a parked wake still expires by its deadline", %{topic: t, live: live} do
    item = Map.put(wake_item("wake:x", "s1", "X", live), :deadline_ms, 150)
    Queue.submit(t, item)
    assert_receive {:"$gen_cast", {:cmd_held, "wake:x"}}, 1_000
    Process.sleep(200)
    Queue.sweep(t)
    f = cast("wake:x")
    refute f["ok"]
    assert f["error"] =~ "expired"
  end

  test "a command resubmitted after its answer gets the stored answer, not a second send", %{topic: t, live: live} do
    Agent.update(live, fn _ -> true end)
    Queue.submit(t, wake_item("wake:d", "s1", "D", live))
    assert_receive {:wake, "s1", "D", _}, 1_000
    assert cast("wake:d")["ok"]
    Queue.submit(t, wake_item("wake:d", "s1", "D", live))
    assert cast("wake:d")["ok"]
    refute_receive {:wake, _, _, _}, 300
  end

  test "a resubmitted open command only moves its answer address" do
    t = "held-#{System.unique_integer([:positive])}"
    {:ok, live} = Agent.start_link(fn -> false end)
    Queue.submit(t, wake_item("wake:m", "s1", "M", live))
    assert_receive {:"$gen_cast", {:cmd_held, "wake:m"}}, 1_000
    flush()
    {:ok, other} = Agent.start_link(fn -> nil end)
    item = wake_item("wake:m", "s1", "M", live)
    Queue.submit(t, %{item | reply_to: other})
    Process.sleep(50)
    assert [%{id: "wake:m", held: true}] = Queue.snapshot(t)
    refute_receive {:wake, _, _, _}, 200
  end

  defp flush do
    receive do
      {:wake, _, _, _} -> flush()
    after
      50 -> :ok
    end
  end
end
