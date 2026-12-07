defmodule PoliankaWeb.HomeReadTest do
  @moduledoc "Lane L (spec c15): the home reader answers like the old reader; Select routes by the page switch."
  use ExUnit.Case, async: false

  alias Polianka.Records.{Shadow, Switch}
  alias PoliankaWeb.{Fixtures, Read}
  alias PoliankaWeb.Read.{Home, Select}

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    c = Fixtures.seed_topic()
    store = Polianka.Topic.store_name()
    Application.put_env(:polianka, :page_topic, c.topic)

    on_exit(fn ->
      Application.delete_env(:polianka, :page_topic)
      Switch.set(store, "lili", "page", c.topic, "old")
      Shadow.reset("page", c.topic)
    end)

    {:ok, Map.put(c, :store, store)}
  end

  test "transcript pages are equal to the old reader's, every window", c do
    for limit <- [1, 2, 3, 100], before <- [nil, 2, 4, 6] do
      opts = [limit: limit, before: before]
      assert Home.transcript(c.child, [store: c.store] ++ opts) == Read.transcript(c.child, opts), inspect(opts)
    end

    assert Home.transcript("s_nope", store: c.store) == Read.transcript("s_nope", [])
  end

  test "node row is the old reader's (tables or fallback)", c do
    {:ok, _} = Read.topic(c.topic)
    assert Home.node(c.child, topic: c.topic) == Read.node(c.child)
    assert Home.node("s_nope", topic: c.topic) == {:error, :not_found}
  end

  test "Select: old answers from the old reader, shadow compares, new answers from home", c do
    assert Select.mode() == {"old", c.topic}
    old = Read.transcript(c.child, limit: 2)
    assert Select.transcript(c.child, limit: 2) == old

    {:ok, _} = Switch.set(c.store, "lili", "page", c.topic, "shadow")
    assert Select.transcript(c.child, limit: 2) == old
    assert Select.node(c.child) == Read.node(c.child)
    assert %{same: 2, differ: 0} = Shadow.report("page", c.topic)

    {:ok, _} = Switch.set(c.store, "lili", "page", c.topic, "new")
    assert Select.transcript(c.child, limit: 2) == old
  end

  test "the hub (no home topic) is always old", c do
    Application.delete_env(:polianka, :page_topic)
    {:ok, _} = Switch.set(c.store, "lili", "page", c.topic, "new")
    assert {"old", nil} = Select.mode()
  end
end
