defmodule Polianka.TopicLink.ForwardTest do
  # the hub never numbers an event of a node-owned topic: the append guard of the core store
  use ExUnit.Case, async: false
  alias Polianka.TopicLink.Forward

  setup do
    owner? = :ets.whereis(Forward.table()) != :undefined
    unless owner?, do: :ets.new(Forward.table(), [:named_table, :public, :set])
    Forward.invalidate()

    on_exit(fn ->
      if not owner? and :ets.whereis(Forward.table()) != :undefined, do: :ets.delete(Forward.table())
    end)
  end

  test "only the core store is guarded: any other store is its own" do
    :ets.insert(Forward.table(), {"t1", true, System.monotonic_time(:millisecond)})
    assert Forward.guard(:some_node_store, "t1", [%{"id" => "x"}], 100) == :local
  end

  test "the owner answer is cached and the catalog change drops it" do
    :ets.insert(Forward.table(), {"t2", true, System.monotonic_time(:millisecond)})
    assert Forward.node_owned?("t2")
    Forward.invalidate()
    assert :ets.lookup(Forward.table(), "t2") == []
  end

  test "an expired entry is read again" do
    :ets.insert(Forward.table(), {"t3", true, System.monotonic_time(:millisecond) - 60_000})
    refute Forward.node_owned?("t3")
  end

  # live 2026-12-04: `Hub.forward/3` bound the topic to the hub argument, so every hub write into a node-owned
  # topic raised FunctionClauseError in GenServer.whereis/1 instead of reaching the node
  test "a node-owned topic goes to the hub process by its name (no hub running: node down, not a raise)" do
    Polianka.Config.put_test(:topic_link_enabled, true)
    on_exit(fn -> Polianka.Config.delete_test(:topic_link_enabled) end)
    :ets.insert(Forward.table(), {"t4", true, System.monotonic_time(:millisecond)})

    assert {:forwarded, {:error, {:topic_node_down, _}}} =
             Forward.guard(Polianka.EventStore, "t4", [%{"id" => "x", "type" => "note"}], 200)
  end

  test "invalidate without the table is fine" do
    :ets.delete(Forward.table())
    assert Forward.invalidate() == :ok
    :ets.new(Forward.table(), [:named_table, :public, :set])
  end
end
