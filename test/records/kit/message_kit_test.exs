defmodule Polianka.Records.Kit.MessageKitTest do
  # The shared reconciler property on `message` requests: a fake session that claims each cmd id once.
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.{Message, Store}

  defp session do
    {:ok, a} = Agent.start(fn -> %{hands: [], turns: %{}} end)
    a
  end

  defp hand(sess) do
    fn r ->
      Agent.update(sess, &%{&1 | hands: [r.id | &1.hands], turns: Map.update(&1.turns, r.id, 1, fn n -> n + 1 end)})
      {:ok, %{"accepted" => true}}
    end
  end

  defp adapter do
    %{
      reconciler: Message,
      kinds: ["message"],
      owner: "node:t1",
      setup: fn store ->
        sess = session()
        delivered? = fn r -> Agent.get(sess, &Map.has_key?(&1.turns, r.id)) end
        %{store: store, sess: sess, hand: hand(sess), delivered?: delivered?, rehand_ms: 50}
      end,
      write: fn ctx, slot, n ->
        id = "m#{n}"

        cmd = %{
          "op" => "rpc",
          "rpc" => %{"type" => "prompt", "message" => "hi #{id}"},
          "session" => "s#{rem(slot, 100)}"
        }

        {:ok, _} = Message.send(ctx.store, "lili", "t1", id, Message.data_of_command(cmd), [])
        {"message", id}
      end,
      # the session claims a cmd id once (`Sends`), so a second hand is no second turn; record how many hands
      check: fn ctx ->
        turns = Agent.get(ctx.state.sess, & &1.turns)

        for {"message", id} <- ctx.keys, r = Store.get(ctx.store, "message", id, "request"), r.state == "done" do
          assert Map.has_key?(turns, id), "#{id} done but never handed"
        end
      end,
      effects: fn ctx -> Agent.get(ctx.state.sess, &Map.keys(&1.turns)) end
    }
  end

  property "message requests pass the reconciler kit" do
    check_reconciler(adapter())
  end
end
