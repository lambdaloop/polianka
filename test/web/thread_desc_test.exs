defmodule PoliankaWeb.TopicLive.ThreadDescTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.TopicLive.ThreadDesc

  @th %{name: "Hub web UI", sessions: [%{name: "a", status: "done"}], claims: [%{text: "Page loads in 244 ms"}]}

  test "hash changes only with content" do
    assert ThreadDesc.hash(@th) == ThreadDesc.hash(Map.put(@th, :at, 1))
    refute ThreadDesc.hash(@th) == ThreadDesc.hash(%{@th | claims: [%{text: "other"}]})
  end

  test "input lists sessions and findings" do
    i = ThreadDesc.input(@th)
    assert i =~ "Thread: Hub web UI" and i =~ "- a (done)" and i =~ "Page loads in 244 ms"
  end

  test "describe uses the subcall answer and is nil without a model" do
    assert ThreadDesc.describe(@th, models: []) == nil
  end

  test "ensure is a no-op in tests and attach adds nil desc" do
    assert ThreadDesc.ensure("t_none", [@th]) == :ok
    assert [%{desc: nil}] = ThreadDesc.attach([@th], "t_none_#{System.unique_integer([:positive])}")
  end
end
