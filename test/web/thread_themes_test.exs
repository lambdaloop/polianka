defmodule PoliankaWeb.TopicLive.ThreadThemesTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.TopicLive.{ThreadThemes, Threads}

  defp ss(n),
    do:
      for(
        i <- 1..n,
        do: %{
          "id" => "s#{i}",
          "name" => "task-#{i}",
          "task_excerpt" => "do thing #{i}",
          "created_at" => "2026-01-0#{rem(i, 9) + 1}"
        }
      )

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
    auto = [
      %{name: "Group A", ids: MapSet.new(["s1", "s2", "s3"]), match: nil},
      %{name: "Group B", ids: MapSet.new(["s4"]), match: nil}
    ]

    ths = Threads.build(ss(5), nil, %{}, %{}, auto)
    assert Enum.sort(Enum.map(ths, & &1.name)) == ["Group A", "Group B", "task-5"]
    ledger = [%{name: "Ledger", ids: MapSet.new(["s1"]), match: nil}]
    ths = Threads.build(ss(5), nil, %{}, %{}, ledger ++ auto)
    assert Enum.find(ths, &(&1.name == "Ledger")).sessions |> Enum.map(& &1["id"]) == ["s1"]
  end

  test "ensure skips small topics and themes is empty without a record" do
    assert ThreadThemes.ensure("t_small", ss(3), nil, []) == :skip
    assert ThreadThemes.themes("t_none_#{System.unique_integer([:positive])}") == []
  end

  defp cs(n), do: for(i <- 1..n, do: {"s#{i}", "task-#{i}"})
  @now 1_000_000

  test "decide: small topics skip, first time past 10 chains groups all" do
    assert ThreadThemes.decide(cs(10), %{}, @now) == :skip
    assert ThreadThemes.decide(cs(11), %{}, @now) == :full
    assert ThreadThemes.decide(cs(11), %{"at" => @now - 60}, @now) == :none
  end

  test "decide: new chains are placed after the debounce, known ones never move" do
    old = %{
      "themes" => %{"A" => ["s1", "s2", "s3", "s4", "s5"], "B" => ["s6", "s7", "s8", "s9", "s10", "s11"]},
      "at" => @now - 700,
      "big_at" => @now - 100
    }

    assert ThreadThemes.decide(cs(11), old, @now) == :none
    assert {:place, [{"s12", _}, {"s13", _}]} = ThreadThemes.decide(cs(13), old, @now)
    assert ThreadThemes.decide(cs(13), %{old | "at" => @now - 60}, @now) == :none
    # chains already seen and left alone are not asked about again
    assert ThreadThemes.decide(cs(13), Map.put(old, "seen", ["s12", "s13"]), @now) == :none
  end

  test "decide: a theme over 12 chains and 35% splits, too many themes or unplaced regroups, both at most every 6 h" do
    big = %{
      "themes" => %{"A" => Enum.map(1..13, &"s#{&1}"), "B" => Enum.map(14..20, &"s#{&1}")},
      "at" => @now,
      "big_at" => 0
    }

    assert ThreadThemes.decide(cs(20), big, @now) == {:split, "A"}
    assert ThreadThemes.decide(cs(20), %{big | "big_at" => @now - 3600}, @now) == :none
    many = %{"themes" => Map.new(1..9, &{"T#{&1}", ["s#{&1}"]}), "at" => @now, "big_at" => 0}
    assert ThreadThemes.decide(cs(9), many, @now) == :full

    alone = %{
      "themes" => %{"A" => ["s1"], "B" => ["s2"]},
      "seen" => Enum.map(3..8, &"s#{&1}"),
      "at" => @now,
      "big_at" => 0
    }

    assert ThreadThemes.decide(cs(8), alone, @now) == :full
  end

  test "place: joins existing themes, 3 chains under one new name become a theme, note line says so" do
    old = %{
      "themes" => %{"Hub web UI" => ["s1"], "Sandbox" => ["s2"]},
      "new" => %{"Billing" => ["s3"]},
      "seen" => ["s3"]
    }

    fresh = [{"s4", "x"}, {"s5", "y"}, {"s6", "z"}, {"s7", "w"}, {"s8", "v"}]
    ans = fn _sys, _in -> "1: hub web ui\n2: Sandbox\n3: NEW Billing\n4: NEW Billing\n5: NEW Mail" end
    {rec, line} = ThreadThemes.run({:place, fresh}, [], old, ask: ans)
    assert rec["themes"]["Hub web UI"] == ["s1", "s4"]
    assert rec["themes"]["Billing"] == ["s3", "s6", "s7"]
    assert rec["new"] == %{"Mail" => ["s8"]}
    assert rec["seen"] == ["s8"]

    assert line ==
             "Threads: 2 new sessions joined Hub web UI (1), Sandbox (1); new theme Billing (3); 1 new session stays on its own"
  end

  test "split keeps the old name for the largest part, regroup reuses names" do
    old = %{"themes" => %{"A" => ["s1", "s2", "s3", "s4"], "B" => ["s5"]}}
    ans = fn _sys, _in -> "Big part: 1, 2, 3\nSmall part: 4" end
    {rec, line} = ThreadThemes.run({:split, "A"}, cs(5), old, ask: ans)
    assert rec["themes"] == %{"A" => ["s1", "s2", "s3"], "Small part" => ["s4"], "B" => ["s5"]}
    assert line == "Threads: split A into A, Small part"

    ans = fn sys, _in ->
      send(self(), {:sys, sys})
      "Alpha: 1, 2\nCee: 3, 4, 5"
    end

    {rec, line} = ThreadThemes.run(:full, cs(5), old, ask: ans)
    assert_received {:sys, sys}
    assert sys =~ "reuse them" and sys =~ "A; B"
    assert rec["themes"] == %{"Alpha" => ["s1", "s2"], "Cee" => ["s3", "s4", "s5"]} and rec["seen"] == []
    assert line == "Threads regrouped into 2 themes: Alpha, Cee (was 2)"
  end

  test "ensure posts one muted note by the manager per change" do
    tid = "t_post_#{System.unique_integer([:positive])}"
    me = self()
    post = fn attrs, sid -> send(me, {:post, attrs, sid}) end
    ans = fn _s, _i -> "Group A: 1, 2, 3, 4, 5, 6\nGroup B: 7, 8, 9, 10, 11" end
    assert ThreadThemes.ensure(tid, ss(11), "mgr1", [], sync: true, persist: false, ask: ans, post: post) == :full

    assert_received {:post, %{"takeaway" => "Threads regrouped into 2 themes: Group A, Group B", "level" => "fyi"},
                     "mgr1"}

    assert ThreadThemes.ensure(tid, ss(11), "mgr1", [], sync: true, persist: false, ask: ans, post: post) == :none
    refute_received {:post, _, _}
    assert length(ThreadThemes.themes(tid)) == 2
  end
end
