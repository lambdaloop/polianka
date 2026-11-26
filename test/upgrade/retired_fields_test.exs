defmodule Polianka.Upgrade.RetiredFieldsTest do
  @moduledoc """
  Hot upgrade from the last TS-era state shapes: Topic.Server (vsn 1) carried the ext socket fields,
  Edge.Runtime (vsn 3) carried runtimes/locks. code_change must drop them, keep everything else, and
  the migrated state must keep serving.
  """
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime
  alias Polianka.Topic.Server, as: TS

  test "Topic.Server vsn 1 -> 2 drops the ext connection fields and keeps the rest" do
    topic = "t_up_" <> Integer.to_string(System.unique_integer([:positive]))

    old = %{
      vsn: 1, topic: topic, conn: %{pid: self(), gen: 3}, ts_host: "h1", hello: %{"x" => 1},
      ext_offline: true, seq: 41, keep_me: :yes
    }

    {:ok, new} = TS.code_change(1, old, [])

    for k <- [:conn, :ts_host, :hello, :ext_offline], do: refute(Map.has_key?(new, k), "#{k} survived")
    assert %{vsn: 4, topic: ^topic, seq: 41, keep_me: :yes} = new
  end

  test "Topic.Server code_change is idempotent on a current state" do
    {:ok, a} = TS.code_change(2, %{vsn: 2, seq: 1}, [])
    assert {:ok, ^a} = TS.code_change(2, a, [])
  end

  test "Edge.Runtime vsn 3 state drops runtimes/locks and maps onto the node (rows, autonomy, per-topic keys)" do
    old = %{runtimes: %{"t1" => "ts"}, locks: %{"t1" => 1}, sessions: %{"s1" => %{"id" => "s1"}}, db: nil, other: 7}
    assert %{rows: %{"s1" => %{"id" => "s1"}}, autonomy: %{}, topics: %{}} = Polianka.Edge.Node.migrate_old_state(old)
    new = Polianka.Edge.TopicEdge.State.migrate(old)
    refute Map.has_key?(new, :runtimes)
    refute Map.has_key?(new, :locks)
    assert %Polianka.Edge.TopicEdge.State{hosts: %{}, host_fails: %{}, autonomy: %{}} = new
    refute Map.has_key?(new, :other)
    assert Polianka.Edge.TopicEdge.State.migrate(new) == new
  end
end
