defmodule Polianka.TopicNode.RunnersTest do
  # a topic node runs its topic's reconcilers on its own topic.db store: there is no Polianka.EventStore on a node
  use ExUnit.Case, async: true

  alias Polianka.Records.Runners
  alias Polianka.Topic.Stores

  test "the node starts the topic runners on its own store, owner node:<topic>" do
    store = Stores.via("tn1")

    assert {nil, {Runners, opts}} = Polianka.TopicNode.runners_child(id: "tn1")
    assert opts[:home] == :topic
    assert opts[:store] == store
    assert opts[:owner] == "node:tn1"
    assert opts[:state] == %{store: store}
  end

  test "no topic runner state names the hub's store" do
    store = Stores.via("tn2")
    {:ok, {_flags, children}} = Runners.init(home: :topic, store: store, owner: "node:tn2", state: %{store: store})
    assert children != []

    for %{start: {_m, _f, [opts]}} <- children do
      assert opts[:store] == store

      refute inspect(opts[:state]) =~ "Polianka.EventStore",
             "#{inspect(opts[:reconciler])} state: #{inspect(opts[:state])}"
    end
  end
end
