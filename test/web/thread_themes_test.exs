defmodule PoliankaWeb.TopicLive.ThreadThemesTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.TopicLive.{ThreadThemes, Threads}

  defp ss(n), do: for(i <- 1..n, do: %{"id" => "s#{i}", "name" => "task-#{i}", "task_excerpt" => "do thing #{i}", "created_at" => "2026-01-0#{rem(i, 9) + 1}"})

  test "chains lists one entry per separate thread with its name and task" do
    cs = ThreadThemes.chains(ss(3), nil, [])
    assert length(cs) == 3
    assert {"s1", l} = Enum.find(cs, &(elem(&1, 0) == "s1"))
    assert l =~ "task-1" and l =~ "do thing 1"
  end

  test "parse maps numbered lines to root ids and ignores junk" do
    cs = ThreadThemes.chains(ss(4), nil, []) |> Enum.sort()
    text = "Here you go\n**Hub web UI**: 1, 3\n- Sandbox and access: 2,4, 99\nnot a line"
    m = ThreadThemes.parse(text, cs)
    ids = Enum.map(cs, &elem(&1, 0))
    assert m["Hub web UI"] == [Enum.at(ids, 0), Enum.at(ids, 2)]
    assert m["Sandbox and access"] == [Enum.at(ids, 1), Enum.at(ids, 3)]
    assert ThreadThemes.parse("nothing", cs) == nil
  end

  test "auto themes group chains into fewer threads, ledger themes still win" do
    auto = [%{name: "Group A", ids: MapSet.new(["s1", "s2", "s3"]), match: nil}, %{name: "Group B", ids: MapSet.new(["s4"]), match: nil}]
    ths = Threads.build(ss(5), nil, %{}, %{}, auto)
    assert Enum.sort(Enum.map(ths, & &1.name)) == ["Group A", "Group B", "task-5"]
    ledger = [%{name: "Ledger", ids: MapSet.new(["s1"]), match: nil}]
    ths = Threads.build(ss(5), nil, %{}, %{}, ledger ++ auto)
    assert Enum.find(ths, &(&1.name == "Ledger")).sessions |> Enum.map(& &1["id"]) == ["s1"]
  end

  test "ensure skips small topics and themes is empty without a record" do
    assert ThreadThemes.ensure("t_small", ss(3), nil, []) == :skipped
    assert ThreadThemes.themes("t_none_#{System.unique_integer([:positive])}") == []
  end
end
