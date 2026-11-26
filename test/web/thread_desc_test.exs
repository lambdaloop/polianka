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

  test "real overview claim rows (takeaway, cl.title) feed the hash and the model input" do
    row = fn tk -> %{id: "r1", takeaway: tk, cl: %{title: "T", state: "current"}} end
    th = %{name: "X", sessions: [%{name: "a", status: "done"}], claims: [row.("Cold load 244 ms")]}
    refute ThreadDesc.hash(th) == ThreadDesc.hash(%{th | claims: [row.("Cold load 244 ms"), row.("New finding")]})
    assert ThreadDesc.input(th) =~ "Cold load 244 ms"
    assert ThreadDesc.input(%{th | claims: [%{id: "r2", cl: %{title: "Only title"}}]}) =~ "Only title"
  end

  test "parse_out splits the title line from the description" do
    assert {"Overview thread freshness", "Threads now refresh."} =
             ThreadDesc.parse_out("TITLE: Overview thread freshness.\nThreads now refresh.")

    assert {nil, "Just text here."} = ThreadDesc.parse_out("Just text here.")
    assert nil == ThreadDesc.parse_out("  ")
  end

  test "ensure is a no-op in tests and attach adds nil desc" do
    assert ThreadDesc.ensure("t_none", [@th]) == :ok
    assert [%{desc: nil}] = ThreadDesc.attach([@th], "t_none_#{System.unique_integer([:positive])}")
  end
end

defmodule PoliankaWeb.TopicLive.ThreadDescStableTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.TopicLive.ThreadDesc

  test "keep_shown never drops a description the view already showed" do
    old = %{threads: [%{name: "A", desc: "shown"}, %{name: "B", desc: nil}]}
    new = %{threads: [%{name: "A", desc: nil}, %{name: "B", desc: "fresh"}]}
    assert %{threads: [%{desc: "shown"}, %{desc: "fresh"}]} = ThreadDesc.keep_shown(new, old)
  end

  test "keep_shown also keeps a shown title" do
    old = %{threads: [%{name: "A", desc: "d", title: "Shown title"}]}
    new = %{threads: [%{name: "A", desc: nil, title: nil}]}
    assert %{threads: [%{title: "Shown title", desc: "d"}]} = ThreadDesc.keep_shown(new, old)
  end

  test "cached overview round-trips for first paint" do
    tid = "t_cache_#{System.unique_integer([:positive])}"
    assert ThreadDesc.cached_ov(tid) == nil
    ThreadDesc.put_ov(tid, %{threads: [%{name: "A"}]})
    assert %{threads: [%{name: "A"}]} = ThreadDesc.cached_ov(tid)
  end
end
