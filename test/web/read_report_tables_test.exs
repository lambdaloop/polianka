defmodule PoliankaWeb.ReadReportTablesTest do
  use ExUnit.Case, async: false
  alias PoliankaWeb.{Fixtures, Read}

  setup_all do
    Fixtures.start_core()
    :ok
  end

  setup do
    {:ok, Fixtures.seed_topic()}
  end

  test "B148: the report still carries the topic's posts and results after reading each table once", c do
    {:ok, _} = Read.topic(c.topic)

    assert {:ok, rep} = Read.report(c.child)
    assert Enum.any?(rep.topic_posts, &(&1["id"] == c.post))
    assert Enum.any?(rep.topic_results, &(&1["id"] == c.result))
  end
end
