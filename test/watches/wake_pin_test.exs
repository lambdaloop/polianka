defmodule Polianka.Watches.WakePinTest do
  @moduledoc "Step 09c pins: the wake batch boundaries and the held/resume behaviour as they are before the queue takes over."
  use ExUnit.Case, async: true
  alias Polianka.Watches
  alias Polianka.Watches.Core
  alias Polianka.Watches.Wake

  defp item(i, kind \\ "done"), do: %{id: "w#{i}", kind: kind, text: "t#{i}", at: i}
  defp key(i), do: {i.id, i.kind, i[:at]}

  test "merge is unique by key and keeps the newest 50" do
    a = for i <- 1..40, do: item(i)
    b = for i <- 31..70, do: item(i)
    merged = Wake.merge(a, b, &key/1)
    assert length(merged) == 50
    assert hd(merged).id == "w21" and List.last(merged).id == "w70"
    assert Wake.merge([item(1)], [item(1)], &key/1) == [item(1)]
  end

  test "a batch is old at batch_ms * 5 and flushes now when it holds 50" do
    refute Wake.old?(100, 199, 20)
    assert Wake.old?(100, 200, 20)
    assert Wake.flush_delay(Enum.map(1..49, &item/1), 20) == 20
    assert Wake.flush_delay(Enum.map(1..50, &item/1), 20) == 0
  end

  test "the command id is the same for the same batch whatever the order, and differs per batch" do
    a = [item(1), item(2)]
    assert Wake.command_id(a) == Wake.command_id(Enum.reverse(a))
    refute Wake.command_id(a) == Wake.command_id([item(1)])
    assert "wake:" <> hex = Wake.command_id(a)
    assert byte_size(hex) == 16
  end

  test "steer kinds make the batch a steer, text is sorted by kind order" do
    {_, text, d, steer} = Wake.compose([item(1, "done"), item(2, "failed")], &Core.wake_order/1)
    assert steer
    assert String.contains?(text, "t1") and String.contains?(text, "t2")
    assert Enum.sort(d["kinds"]) == ["done", "failed"]
    # done is a result: it steers a running turn too (see WakeSteerTest)
    {_, _, _, steer2} = Wake.compose([item(1, "done")], &Core.wake_order/1)
    assert steer2
  end

  defp start(name, cfg) do
    me = self()

    base = %{
      emit: fn t, n, p, tk -> send(me, {:emit, t, n, p, tk}) end,
      wake: fn o, text, d, m ->
        send(me, {:wake, o, text, d, m})
        :delivered
      end,
      batch_ms: 20,
      min_every: 1,
      run: fn _, _, _, _ -> %{exit: 0, stdout: "x", stderr: "", ms: 1, error: false} end
    }

    start_supervised!({Watches, name: name, cfg: Map.merge(base, cfg)})
    name
  end

  defp held_row(i) do
    s =
      Core.normalize(%{name: "j#{i}", check: "squeue", done_when: %{regex: "DONE"}, wake: "look", every: 60},
        min_every: 1
      )

    %{
      "id" => "w#{i}",
      "name" => "j#{i}",
      "owner" => "s1",
      "spec" => JSON.encode!(s),
      "state" => "done",
      "created_at" => "2026-01-01T00:00:00Z",
      "held_wakes" => [%{"kind" => "done", "digest" => "j#{i} DONE", "at" => "2026-01-01T00:00:0#{rem(i, 10)}Z"}]
    }
  end

  test "wakes held for an away owner come out as one batch on resume" do
    me = self()
    {:ok, live} = Agent.start_link(fn -> false end)

    wake = fn o, text, d, m ->
      if Agent.get(live, & &1),
        do:
          (
            send(me, {:wake, o, text, d, m})
            :delivered
          ),
        else: :pending_resume
    end

    hub = start(:pin_hub_one, %{wake: wake})
    assert {:ok, 0} = Watches.restore(hub, Enum.map(1..3, &held_row/1), [])
    refute_receive {:wake, _, _, _, _}, 100
    Agent.update(live, fn _ -> true end)
    Watches.owner_resumed(hub, "s1")
    assert_receive {:wake, "s1", text, %{"watches" => ids}, _}, 1000
    assert Enum.sort(ids) == ["w1", "w2", "w3"]
    assert text =~ "j1 DONE" and text =~ "j3 DONE"
    refute_receive {:wake, _, _, _, _}, 150
  end

  test "resume with nothing held sends nothing, and the owner's wakes are not sent twice" do
    hub = start(:pin_hub_two, %{})
    Watches.owner_resumed(hub, "s1")
    refute_receive {:wake, _, _, _, _}, 150
    assert {:ok, 0} = Watches.restore(hub, [held_row(1)], [])
    Watches.owner_resumed(hub, "s1")
    assert_receive {:wake, "s1", _, _, _}, 1000
    Watches.owner_resumed(hub, "s1")
    refute_receive {:wake, _, _, _, _}, 150
  end
end
