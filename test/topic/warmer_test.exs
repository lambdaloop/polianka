defmodule Polianka.Topic.WarmerTest do
  # global :persistent_term key
  use ExUnit.Case, async: false
  alias Polianka.Topic.Warmer

  test "runs at most 2 topics at once and records progress" do
    me = self()
    {:ok, gauge} = Agent.start_link(fn -> {0, 0} end)
    tids = for i <- 1..7, do: "t_w#{i}"

    start = fn tid ->
      Agent.update(gauge, fn {c, m} -> {c + 1, max(m, c + 1)} end)
      send(me, {:started, tid, self()})
      receive do: (:go -> :ok)
      Agent.update(gauge, fn {c, m} -> {c - 1, m} end)
      {:ok, self()}
    end

    runner = Task.async(fn -> Warmer.run(topics: tids, start: start) end)

    for k <- 1..7 do
      assert_receive {:started, _, pid}, 5_000
      st = Warmer.state()
      assert %{total: 7, finished_at: nil} = st
      assert st.done == k - 1 or st.done == k - 2
      assert Warmer.label() =~ ~r"^warming up \d/7$"
      send(pid, :go)
      # wait for the done counter to move before the next one
      wait_until(fn -> Warmer.state().done >= k end)
    end

    Task.await(runner)
    assert %{done: 7, total: 7, finished_at: f, started: s} = Warmer.state()
    assert is_integer(f) and f >= s
    assert Warmer.label() == nil
    assert {0, m} = Agent.get(gauge, & &1)
    assert m <= 2
  end

  defp wait_until(f, n \\ 1000) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("condition not reached")
      true -> Process.sleep(1); wait_until(f, n - 1)
    end
  end
end
