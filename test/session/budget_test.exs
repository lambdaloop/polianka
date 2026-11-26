defmodule Polianka.Session.BudgetTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Budget

  setup do
    id = "bt-#{System.unique_integer([:positive])}"
    clock = :counters.new(1, [])
    {:ok, b} = start_supervised({Budget, id: id, now: fn -> :counters.get(clock, 1) end})
    {:ok, id: id, b: b, tick: fn ms -> :counters.add(clock, 1, ms) end}
  end

  defp gen(id, reason) do
    c = spawn(fn -> receive do: (r -> exit(r)) end)
    s = spawn(fn -> receive do: (r -> exit(r)) end)
    :ok = Budget.started(id, c, :conn)
    :ok = Budget.started(id, s, :server)
    {c, s, reason}
  end

  # like a supervisor restart: the members are dead before the next start
  defp die({c, s, {:conn, r}}),
    do:
      (
        send(c, r)
        send(s, :shutdown)
        gone([c, s])
      )

  defp die({_c, s, r}),
    do:
      (
        send(s, r)
        gone([s])
      )

  defp gone(pids) do
    for p <- pids do
      ref = Process.monitor(p)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end
  end

  test "exhausted exactly at 5 failures in 60 s, not before", %{id: id} do
    for i <- 1..5 do
      assert Budget.check(id) == :ok, "start #{i}"
      gen(id, :boom) |> die()
    end

    assert Budget.check(id) == :exhausted
  end

  test "normal, shutdown and {:shutdown, _} are not failures", %{id: id} do
    for r <- [:normal, :shutdown, {:shutdown, :bye}, :normal, :shutdown, :normal] do
      gen(id, r) |> die()
    end

    assert Budget.check(id) == :ok
    assert Budget.failures(id) == []
    refute Budget.failure?(:normal)
    assert Budget.failure?(:killed)
  end

  test "a Conn crash that takes the Server down counts once", %{id: id} do
    for _ <- 1..4, do: gen(id, {:conn, :closed}) |> die()
    assert Budget.check(id) == :ok
    assert length(Budget.failures(id)) == 4
  end

  test "failures age out of the 60 s window; reset clears", %{id: id, tick: tick} do
    for _ <- 1..4, do: gen(id, :boom) |> die()
    Budget.check(id)
    tick.(61_000)
    gen(id, :boom) |> die()
    assert Budget.check(id) == :ok
    assert length(Budget.failures(id)) == 1
    for _ <- 1..4, do: gen(id, :boom) |> die()
    assert Budget.check(id) == :exhausted
    :ok = Budget.reset(id)
    assert Budget.check(id) == :ok
  end

  test "no budget registered (bare Server in a test): always ok" do
    assert Budget.check("nope-#{System.unique_integer()}") == :ok
  end
end
