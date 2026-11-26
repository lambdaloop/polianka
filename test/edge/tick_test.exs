defmodule Polianka.Edge.TickTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Tick

  defmodule M do
    def info("ok"), do: %{status: :idle}
    def info("err"), do: %{status: :errored}
    def info("slow"), do: exit({:timeout, {GenServer, :call, [:x, :info, 5000]}})
    def info("boom"), do: raise("x")
    def info(_), do: exit(:noproc)
  end

  test "targets are live managers and roots with a topic" do
    s = %{
      "m" => %{"id" => "m", "role" => "manager", "status" => "idle", "topic" => "t"},
      "r" => %{"id" => "r", "role" => "root", "status" => "failed", "topic" => "t"},
      "w" => %{"id" => "w", "role" => "worker", "status" => "idle", "topic" => "t"},
      "n" => %{"id" => "n", "role" => "manager", "status" => "idle", "topic" => nil}
    }

    assert Tick.targets(s, ["idle"]) == ["m"]
  end

  test "probe and looks classify answers" do
    looks = Map.new(Tick.looks(M, ["ok", "err", "slow", "boom", "gone"]))

    assert Map.new(looks, fn {k, v} -> {k, Tick.classify(v)} end) ==
             %{"ok" => :healthy, "err" => :errored, "slow" => :slow, "boom" => :gone, "gone" => :gone}
  end

  test "slow verdict warns once, waits, then declares hung" do
    assert [:warn, :wait, :wait, :hung, :hung] == for(n <- 1..5, do: Tick.slow_verdict(n, 4))
  end

  test "due only when no probe runs or it is stale" do
    assert Tick.due?(nil, 100, 30)
    refute Tick.due?(90, 100, 30)
    assert Tick.due?(60, 100, 30)
  end
end
