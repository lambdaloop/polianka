defmodule Polianka.Commands.RetryTest do
  use ExUnit.Case, async: true
  alias Polianka.Commands.{Dispatch, Retry}

  test "transient errors and backoff" do
    errs = [:noproc, :not_running, :closed, :timeout, :disconnected, :busy, {:noproc, :x}, "edge disconnected"]
    for e <- errs, do: assert(Retry.transient?(e))
    refute Retry.transient?("bad args")
    # live 2026-12-08: a link call with no process answered {:error, {:down, :noproc}} and the command went dead at once
    assert Retry.transient?({:error, {:down, :noproc}})
    assert {:retry, 100} = Retry.decide({:error, {:down, :noproc}}, 1, 0, "answer_ask")
    refute Retry.transient?({:error, "bad args"})
    refute Retry.transient?({:refused, "connection closed"})
    assert Enum.map(1..8, &Retry.backoff_ms/1) == [100, 200, 400, 800, 1600, 3200, 5000, 5000]
  end

  test "deadlines: message 24 h, control 60 s" do
    assert Retry.decide(:busy, 1, 24 * 3_600_000, "rpc") == :expired
    assert {:retry, 100} = Retry.decide(:busy, 1, 1000, "rpc")
    assert Retry.decide(:busy, 1, 61_000, "set_mode") == :expired
  end

  test "a poison command is dead after 5 attempts and a later command still goes through" do
    me = self()

    poison = fn n ->
      send(me, {:try, n})
      {:error, :busy}
    end

    assert {:error, :dead, :busy, 5} =
             Dispatch.run(%{"op" => "rpc"}, poison, sleep: fn ms -> send(me, {:sleep, ms}) end)

    assert_received {:sleep, 800}
    assert {:ok, %{"ok" => 1}, 1} = Dispatch.run(%{"op" => "rpc"}, fn _ -> {:ok, %{"ok" => 1}} end)
  end

  test "a permanent error is not retried; success after a transient one" do
    assert {:error, :dead, "bad", 1} =
             Dispatch.run(%{"op" => "rpc"}, fn _ -> {:error, "bad"} end, sleep: fn _ -> :ok end)

    assert {:ok, :r, 3} =
             Dispatch.run(%{"op" => "rpc"}, fn n -> if n < 3, do: {:error, :closed}, else: {:ok, :r} end,
               sleep: fn _ -> :ok end
             )
  end

  test "an expired command stops retrying" do
    clock = fn -> 25 * 3_600_000 end

    assert {:error, :expired, :busy, 1} =
             Dispatch.run(%{"op" => "rpc"}, fn _ -> {:error, :busy} end, sleep: fn _ -> :ok end, now: 0, clock: clock)
  end

  test "steer overtakes follow_up" do
    q = [
      %{"id" => 1, "rpc" => %{"type" => "follow_up"}},
      %{"id" => 2, "rpc" => %{"type" => "steer"}},
      %{"id" => 3, "rpc" => %{"type" => "prompt"}}
    ]

    assert Enum.map(Retry.order(q), & &1["id"]) == [2, 1, 3]
  end
end
