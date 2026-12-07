defmodule Polianka.Topic.WakeDelegatedMovedTest do
  # A topic moved to its topic node is only a copy on the hub: the hub folds the node's ask.created events while
  # it catches up, and must not write a card wake record (or start a wake loop) for them. Live: six shadow wake
  # records stuck "new" in the hub store past their deadline (monitor DeadlineHasReason).
  use ExUnit.Case, async: false

  import Polianka.Records.ReconcilerKit, only: [start_store: 1]

  alias Polianka.Records.{Store, Switch}
  alias Polianka.Topic.{Effects, Owner}

  defmodule Proj do
    def rows(asks, "asks"), do: asks
  end

  setup do
    topic = "t_wake_moved_#{System.unique_integer([:positive])}"
    store = start_store(:event_store)
    {:ok, _} = Switch.set(store, "lili", "wake", topic, "new")
    on_exit(fn -> Owner.unmark(topic) end)
    %{store: store, topic: topic}
  end

  defp st(store, topic, aid),
    do: %{native: "ws1", topic: topic, store_name: store, proj_mod: Proj, proj: [%{"id" => aid}]}

  defp created(aid), do: [%{"type" => "ask.created", "payload" => %{"id" => aid}}]

  test "the owning server writes the card wake record", %{store: store, topic: topic} do
    :ok = Effects.wake_delegated(st(store, topic, "a1"), created("a1"))
    assert %{state: "new"} = Store.get(store, "wake", "card:a1", "request")
  end

  test "a moved topic's copy writes no card wake", %{store: store, topic: topic} do
    Owner.mark(topic, :moved)
    :ok = Effects.wake_delegated(st(store, topic, "a1"), created("a1"))
    assert Store.list(store, kinds: ["wake"]) == []
  end
end
