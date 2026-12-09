defmodule PoliankaWeb.LiveSubagentsTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.Read.Jobs

  @rows [
    %{"id" => "a1", "status" => "running", "node" => "n1"},
    %{"id" => "a2", "status" => "complete", "node" => "n1"},
    %{"id" => "a3", "status" => "idle", "node" => "n2"}
  ]

  defmodule SliceRead do
    # a node that honours `where:` like the real one
    def table(_tid, "subagents", opts), do: {:ok, PoliankaWeb.LiveSubagentsTest.slice(opts)}

    def table(_tid, _table, _opts), do: {:ok, []}
    def table(_tid, _table), do: {:ok, []}
  end

  defmodule OldRead do
    # a stub or an old read module with the two-argument table only
    def table(_tid, "subagents"), do: {:ok, PoliankaWeb.LiveSubagentsTest.rows()}
    def table(_tid, _table), do: {:ok, []}
  end

  def rows, do: @rows
  def slice(opts), do: PoliankaWeb.Read.Fields.take(@rows, opts)

  test "only the rows that can be live are asked for: the read applies the where filter and drops the rest" do
    Polianka.Config.put_test(:test_web_read, SliceRead)

    assert Enum.map(Jobs.live_subagents("t1"), & &1["id"]) == ["a1", "a3"]
  end

  test "a read without the three-argument table falls back to the whole table" do
    Polianka.Config.put_test(:test_web_read, OldRead)

    assert Enum.map(Jobs.live_subagents("t1"), & &1["id"]) == ["a1", "a2", "a3"]
  end
end
