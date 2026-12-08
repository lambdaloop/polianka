defmodule Polianka.Records.Kit.FakeKitTest do
  # The shared reconciler property on the kit's toy reconciler (c14 day 0: the toy passes, a broken toy fails).
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.{ReconcilerKit, Record, Store}
  alias Polianka.Records.ReconcilerKit.{Fake, Property}

  defmodule DoubleAct do
    @moduledoc "Broken toy: every pass of a request appends an effect, with no memory of an earlier act."
    use Polianka.Records.Reconciler

    @impl true
    def fetch(_key, _agent), do: {:ok, nil}

    @impl true
    def reconcile(%Record{half: "request"} = r, _actual, agent) do
      Agent.update(agent, &Map.update(&1, r.id, 1, fn n -> n + 1 end))
      {:advance, "done", "delivered"}
    end
  end

  defmodule NoEnd do
    @moduledoc "Broken toy: answers ok also for an ending record."
    use Polianka.Records.Reconciler

    @impl true
    def fetch(_key, _st), do: {:ok, nil}

    @impl true
    def reconcile(%{wanted: w}, _actual, _st), do: {:ok, "applied v#{w.version}"}
  end

  defp want(ctx, slot, n) do
    id = "s#{slot}"
    {:ok, _} = Store.want(ctx.store, "lili", "session_settings", id, topic: "t1", owner: "node:t1", data: %{"n" => n})
    {"session_settings", id}
  end

  defp request(ctx, _slot, n) do
    id = "m#{n}"
    {:ok, _} = Store.request(ctx.store, "lili", "message", id, topic: "t1", owner: "node:t1", data: %{"n" => n})
    {"message", id}
  end

  defp fake_adapter(kind) do
    %{
      reconciler: Fake,
      kinds: [kind],
      owner: "node:t1",
      setup: fn _store -> ReconcilerKit.new_fake() end,
      write: if(kind == "message", do: &request/3, else: &want/3),
      check: fn ctx ->
        world = ReconcilerKit.world(ctx.state)

        for {"session_settings", id} = key <- ctx.keys do
          w = Store.get(ctx.store, "session_settings", id, "wanted")
          if Record.ending?(w), do: refute(Map.has_key?(world, key)), else: assert(world[key] == w.data)
        end
      end,
      effects: fn ctx -> ReconcilerKit.world(ctx.state) end
    }
  end

  property "the toy reconciler passes the kit on wanted records" do
    check_reconciler(fake_adapter("session_settings"))
  end

  property "the toy reconciler passes the kit on requests" do
    check_reconciler(fake_adapter("message"))
  end

  test "a reconciler that acts again after a crash between act and record fails the kit" do
    adapter = %{
      reconciler: DoubleAct,
      kinds: ["message"],
      owner: "node:t1",
      setup: fn _ -> elem(Agent.start(fn -> %{} end), 1) end,
      write: &request/3,
      check: fn ctx -> assert Enum.all?(Agent.get(ctx.state, & &1), fn {_id, n} -> n == 1 end) end
    }

    assert_raise ExUnit.AssertionError, fn -> Property.run(adapter, {:hints, [{:fault, :crash_act}, {:write, 0}]}) end
    Property.run(adapter, {:hints, [{:write, 0}]})
  end

  test "a reconciler that ignores ending fails the kit" do
    adapter = %{
      reconciler: NoEnd,
      kinds: ["session_settings"],
      owner: "node:t1",
      setup: fn _ -> nil end,
      write: &want/3
    }

    Property.run(adapter, {:hints, [{:write, 0}]})

    assert_raise ExUnit.AssertionError, ~r/did not settle/, fn ->
      Property.run(adapter, {:hints, [{:end_mid, 0, :hold_before}]})
    end
  end
end
