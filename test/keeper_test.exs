defmodule Polianka.KeeperTest do
  use ExUnit.Case, async: true

  defmodule Flaky do
    use GenServer
    def start_link(test), do: GenServer.start_link(__MODULE__, test)
    def init(test), do: (send(test, {:started, self()}); {:ok, test})
  end

  defmodule NeverStarts do
    def start_link(test), do: (send(test, :tried); {:error, :nope})
  end

  defp child(sup, id), do: Enum.find_value(Supervisor.which_children(sup), fn {i, p, _, _} -> i == id && p end)

  test "a crashing child restarts with backoff and the keeper and its siblings stay up" do
    {:ok, sup} =
      Supervisor.start_link(
        [{Polianka.Keeper, {{Flaky, self()}, [base_ms: 5, max_ms: 20]}}, %{id: :sib, start: {Agent, :start_link, [fn -> 1 end]}}],
        strategy: :one_for_one, max_restarts: 1, max_seconds: 60)

    keeper = child(sup, {Polianka.Keeper, Flaky})
    sib = child(sup, :sib)

    # retries back off in ms; the bound is generous so a loaded parallel run does not flake
    for _ <- 1..6 do
      assert_receive {:started, pid}, 5_000
      Process.exit(pid, :kill)
    end

    assert_receive {:started, pid}, 5_000
    assert Polianka.Keeper.child(keeper) == pid
    assert child(sup, {Polianka.Keeper, Flaky}) == keeper
    assert child(sup, :sib) == sib
    Supervisor.stop(sup)
  end

  test "a child that fails to start is retried, not escalated" do
    {:ok, k} = Polianka.Keeper.start_link({%{id: NeverStarts, start: {NeverStarts, :start_link, [self()]}}, [base_ms: 5, max_ms: 10]})
    for _ <- 1..3, do: assert_receive(:tried, 5_000)
    assert Process.alive?(k)
    assert Polianka.Keeper.child(k) == nil
  end
end
