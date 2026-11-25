defmodule Polianka.Upgrade.RetiredFieldsTest do
  @moduledoc """
  Hot upgrade from the last TS-era state shapes: Topic.Server (vsn 1) carried the ext socket fields,
  Edge.Runtime (vsn 3) carried runtimes/locks. code_change must drop them, keep everything else, and
  the migrated state must keep serving.
  """
  use ExUnit.Case, async: true

  alias Polianka.Topic.Server, as: TS
  alias Polianka.Edge.Runtime

  test "Topic.Server vsn 1 -> 2 drops the ext connection fields and keeps the rest" do
    topic = "t_up_" <> Integer.to_string(System.unique_integer([:positive]))

    old = %{
      vsn: 1, topic: topic, conn: %{pid: self(), gen: 3}, ts_host: "h1", hello: %{"x" => 1},
      ext_offline: true, seq: 41, keep_me: :yes
    }

    # cache_init registers an ETS table owned by the calling process, so run it in its own process
    {:ok, new} = Task.async(fn -> TS.code_change(1, old, []) end) |> Task.await()

    for k <- [:conn, :ts_host, :hello, :ext_offline], do: refute(Map.has_key?(new, k), "#{k} survived")
    assert %{vsn: 2, topic: ^topic, seq: 41, keep_me: :yes} = new
  end

  test "Topic.Server code_change is idempotent on a current state" do
    {:ok, a} = Task.async(fn -> TS.code_change(2, %{vsn: 2, seq: 1}, []) end) |> Task.await()
    assert {:ok, ^a} = TS.code_change(2, a, [])
  end

  test "Edge.Runtime vsn 3 -> 4 drops runtimes/locks, keeps sessions and fills later fields" do
    old = %{runtimes: %{"t1" => "ts"}, locks: %{"t1" => 1}, sessions: %{"s1" => %{"id" => "s1"}}, other: 7}
    assert {:ok, new} = Runtime.code_change(3, old, [])
    refute Map.has_key?(new, :runtimes)
    refute Map.has_key?(new, :locks)
    assert %{sessions: %{"s1" => _}, other: 7, hosts: %{}, host_fails: %{}, autonomy: %{}} = new
    assert {:ok, ^new} = Runtime.code_change(4, new, [])
  end
end
